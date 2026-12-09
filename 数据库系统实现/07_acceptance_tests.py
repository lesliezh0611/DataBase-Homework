#!/usr/bin/env python3
"""Run the five-module acceptance suite after loading scripts 02–06 on an isolated instance.

Cases commit synthetic transactions in sams_ops and save their findings in
sams_ops_acceptance.results. A nonzero exit status means one or more cases
did not pass in full.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import json
from pathlib import Path
import re
import subprocess
from tempfile import NamedTemporaryFile
import time


HERE = Path(__file__).resolve().parent
MEMBER, STORE, ONLINE, STOCK, SERVICE = (
    "会籍管理", "线下销售", "线上销售与配送", "商品、库存与采购", "售后与管理"
)
DAY = "2026-12-09"
NOW = f"{DAY} 10:00:00"
RICE = "B20261010_RICE_01"
MILK_A = "B20261201_MILK_A"
MILK_B = "B20261203_MILK_B"
WINE = "B20260901_WINE_01"


def literal(value):
    if value is None:
        return "NULL"
    if isinstance(value, (int, float)):
        return str(value)
    if isinstance(value, (list, dict)):
        value = json.dumps(value, ensure_ascii=False)
    return "CONVERT(X'" + value.encode("utf-8").hex() + "' USING utf8mb4)"


def call(name, *args):
    return f"CALL {name}({', '.join(map(literal, args))});"


def verify(actual, expected):
    if actual != expected:
        raise AssertionError(f"预期 {expected}，实测 {actual}")


class Database:
    def __init__(self, credentials):
        self.credentials = credentials
        self.accounts = {}

    def command(self, role=None, database="sams_ops"):
        options = self.accounts[role] if role else self.credentials
        return ["mysql", f"--defaults-file={options}", "--batch", "--skip-column-names",
                "--connect-timeout=5", *([database] if database else [])]

    def raw(self, sql, role=None, database="sams_ops"):
        return subprocess.run(self.command(role, database), input=sql, encoding="utf-8",
                              capture_output=True, timeout=15)

    def sql(self, sql, role=None, database="sams_ops"):
        result = self.raw(sql, role, database)
        if result.returncode:
            raise RuntimeError(result.stderr.strip())
        return result.stdout.rstrip("\n")

    def reject(self, sql, code, message, role=None):
        result = self.raw(sql, role)
        if result.returncode == 0 or not re.search(rf"ERROR {code}\b", result.stderr) or message not in result.stderr:
            raise AssertionError(f"预期错误 {code}（{message}），实测 {result.stderr.strip() or '语句被接受'}")
        return f"{code}（{message}）"

    def equals(self, sql, expected, role=None):
        verify(self.sql(sql, role), str(expected))

    def inventory(self, location, batch):
        return tuple(map(int, self.sql(f"""
            SELECT on_hand_qty, reserved_qty, available_qty FROM v_batch_inventory_available
            WHERE location_id={literal(location)} AND batch_no={literal(batch)}
        """).split("\t")))

    def place(self, order, sku, qty, *, zone="Z001", card="AT_CARD", buyer=None,
              address="杭州市西湖区测试地址", items=None):
        if items is None:
            items = [{"line_no": 1, "sku_id": sku, "qty": qty}]
        args = (order, card, buyer, zone, address, items, NOW)
        return f"CALL sp_online_place_order({', '.join(map(literal, args))}, @warehouse);"

    def checkout(self, order, items, *, card="AT_CARD"):
        return call("sp_store_checkout", order, "ST001", card, "EMP003", f"{order}_PAY", "微信支付", items, NOW)

    def returns(self, order, number, *, location=None, qty=None, at=NOW):
        rows = self.sql(f"""
            SELECT allocation_id, sold_qty FROM sales_batch_allocation
            WHERE order_no={literal(order)} ORDER BY line_no, allocation_id
        """).splitlines()
        if qty is not None:
            rows = rows[:1]
        items = []
        for line, allocation in enumerate(rows, 1):
            allocation_id, sold = map(int, allocation.split("\t"))
            items.append({"return_line_no": line, "allocation_id": allocation_id,
                          "requested_qty": sold if qty is None else qty})
        return call("sp_apply_return", number, order, location, "验收退货", items, at)

    def race(self, prefix="AT_RACE", workers=2, *, sku="SKU00011", batch=WINE, qty=1):
        before = self.inventory("WH001", batch)
        expected_winners = min(workers, before[2] // qty)
        verify(0 < expected_winners < workers, True)
        sql = ("SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ; "
               "SET SESSION innodb_lock_wait_timeout=8;")
        cases = {f"{prefix}_{index:02d}": self.place(f"{prefix}_{index:02d}", sku, qty)
                 for index in range(workers)}
        with subprocess.Popen([*self.command(), "--unbuffered"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8") as blocker:
            blocker.stdin.write(f"""START TRANSACTION;
                SELECT 'locked' FROM batch_inventory
                WHERE location_id='WH001' AND batch_no={literal(batch)} FOR UPDATE;\n""")
            blocker.stdin.flush()
            verify(blocker.stdout.readline().strip(), "locked")
            with ThreadPoolExecutor(max_workers=workers) as pool:
                jobs = {name: pool.submit(self.raw, sql + statement + "SELECT @@session.transaction_isolation;",
                                          "u_online_app")
                        for name, statement in cases.items()}
                try:
                    deadline = time.monotonic() + 3
                    while time.monotonic() < deadline:
                        waits = self.sql("SELECT COUNT(DISTINCT REQUESTING_THREAD_ID) "
                                         "FROM performance_schema.data_lock_waits;")
                        if int(waits) >= workers:
                            break
                        time.sleep(0.05)
                finally:
                    blocker.stdin.write("COMMIT;\n")
                    blocker.stdin.close()
                results = {name: job.result() for name, job in jobs.items()}
        winners = [name for name, result in results.items() if not result.returncode]
        observed = self.inventory("WH001", batch)
        for winner in winners:
            self.sql(call("sp_online_cancel_order", winner, NOW), "u_online_app")
        verify(int(waits), workers)
        order_ids = ", ".join(map(literal, cases))
        db_orders = self.sql(f"SELECT COUNT(*) FROM sales_order WHERE order_no IN ({order_ids})")
        verify(self.inventory("WH001", batch), before)
        evidence = (f"{waits} 个会话等锁，实测 {len(winners)} 笔成功、{db_orders} 笔落库。"
                    f"取消前在库 {observed[0]}、有效预占 {observed[1]}、可售 {observed[2]}。")
        if len(winners) != expected_winners:
            return "未通过", f"预期 {expected_winners} 笔成功。{evidence}"
        reserved = expected_winners * qty
        verify(observed, (before[0], before[1] + reserved, before[2] - reserved))
        verify(db_orders, str(expected_winners))
        for result in results.values():
            if result.returncode:
                if "ERROR 1644" not in result.stderr or "并发预占失败" not in result.stderr:
                    raise AssertionError(result.stderr.strip())
            else:
                verify(result.stdout.strip(), "REPEATABLE-READ")
        return f"{evidence}取消测试单后可售恢复为 {before[2]}，会话隔离级别仍为 REPEATABLE READ"


class Suite:
    def __init__(self, db):
        self.db = db
        self.results = []

    def case(self, module, key, title):
        def run(test):
            try:
                evidence = test()
                status, evidence = evidence if isinstance(evidence, tuple) else ("通过", evidence)
            except AssertionError as error:
                status, evidence = "未通过", str(error)
            except (RuntimeError, subprocess.TimeoutExpired) as error:
                status, evidence = "执行异常", str(error)
            self.results.append((len(self.results) + 1, module, key, title, status, evidence))
            print(f"{key} | {status} | {title} | {evidence}", flush=True)
            return test
        return run

    def save(self):
        values = ",\n".join(f"({', '.join(map(literal, row))})" for row in self.results)
        self.db.sql(f"INSERT INTO sams_ops_acceptance.results VALUES {values};")


def line(number, sku, *batches):
    return {"line_no": number, "sku_id": sku, "qty": sum(qty for _, qty in batches),
            "batches": [{"batch_no": batch, "sold_qty": qty} for batch, qty in batches]}


def qc(number, qty, result, disposal):
    return {"return_line_no": number, "approved_qty": qty,
            "qc_result": result, "disposal_method": disposal}


def run_cases(suite):
    db = suite.db
    case = suite.case

    @case(MEMBER, "F02", "新办、续费与亲友卡激活")
    def _():
        role = "u_membership_clerk"
        db.sql(call("sp_open_membership", "AT_MEM", "验收会员", "00000000001", "AT_CARD", "ST001",
                    "EMP001", "普通会籍", "AT_MP_OPEN", 260, "2025-12-09 09:00:00"), role)
        db.sql(call("sp_add_family_card", "AT_CARD", "AT_FAMILY", "验收亲友", "亲友", "00000000002"), role)
        db.sql(call("sp_renew_membership", "AT_CARD", "ST001", "EMP001", "卓越会籍",
                    "AT_MP_RENEW", 680, "2026-12-05 09:00:00"), role)
        db.equals("""SELECT period_start, period_end, membership_type, amount
                     FROM membership_period JOIN membership_payment USING(payment_no)
                     WHERE member_id='AT_MEM' ORDER BY period_start""",
                  "2025-12-09\t2026-12-08\t普通会籍\t260.00\n2026-12-09\t2027-12-08\t卓越会籍\t680.00", role)
        db.equals("SELECT card_type,activation_status FROM member_card WHERE card_no='AT_FAMILY'",
                  "亲友卡\t已激活", role)
        return "周期无重叠；保留 260 元和 680 元两笔缴费；亲友卡已激活"

    @case(MEMBER, "F01・R01", "验卡与过期拦截")
    def _():
        db.equals(f"""SELECT fn_is_card_valid('AT_CARD','{DAY}'),
                      fn_is_card_valid('AT_FAMILY','{DAY}'), fn_is_card_valid('SC800008','{DAY}')""",
                  "1\t1\t0", "u_cashier")
        db.reject(db.checkout("AT_EXPIRED", [line(1, "SKU00008", (RICE, 1))], card="SC800008"),
                  1644, "验卡失败", "u_cashier")
        db.equals("SELECT COUNT(*) FROM sales_order WHERE order_no='AT_EXPIRED'", 0)
        return "主卡及亲友卡有效；过期卡无法结账，订单未落库"

    store_stock = {batch: db.inventory("ST001", batch)[0] for batch in (MILK_A, MILK_B, RICE)}

    @case(STORE, "F04", "用收银员账号新建门店订单并实收")
    def _():
        db.sql(db.checkout("AT_STORE", [line(1, "SKU00001", (MILK_A, 1), (MILK_B, 1)),
                                       line(2, "SKU00008", (RICE, 1))]), "u_cashier")
        db.equals("""SELECT order_status, cashier_id, payment_status, amount
                     FROM sales_order JOIN payment_record USING(order_no) WHERE order_no='AT_STORE'""",
                  "已完成\tEMP003\t支付成功\t178.80")
        db.equals("SELECT COUNT(*) FROM sales_order_item WHERE order_no='AT_STORE'", 2)
        return "1 张订单、2 条明细、1 笔成功支付，实收 178.80 元"

    @case(STORE, "F03", "成交价采用会员价并存快照")
    def _():
        db.equals("SELECT deal_price FROM sales_order_item WHERE order_no='AT_STORE' ORDER BY line_no",
                  "39.90\n99.00")
        db.equals("""START TRANSACTION; UPDATE product_sku SET member_price=42.90 WHERE sku_id='SKU00001';
                     SELECT deal_price FROM sales_order_item WHERE order_no='AT_STORE' AND line_no=1;
                     ROLLBACK;""", "39.90")
        return "鲜牛奶成交价 39.90 元，商品调价后历史订单仍保留原成交价"

    @case(STORE, "F05・R03・C02", "实际销售批次拆分与数量核验")
    def _():
        db.equals("""SELECT batch_no,sold_qty FROM sales_batch_allocation JOIN batch_inventory USING(stock_item_id)
                     WHERE order_no='AT_STORE' AND line_no=1 ORDER BY batch_no""",
                  f"{MILK_A}\t1\n{MILK_B}\t1")
        mismatch = line(1, "SKU00001", (MILK_A, 1))
        mismatch["qty"] = 2
        db.reject(db.checkout("AT_MISMATCH", [mismatch]), 1644, "实际销售批次数量之和", "u_cashier")
        db.equals("SELECT COUNT(*) FROM sales_order WHERE order_no='AT_MISMATCH'", 0)
        return "同一明细登记两个实际销售批次；批次数量与销售数量不符时整单回滚"

    @case(STOCK, "F06・R02", "门店按实际售出批次扣减及记流水")
    def _():
        for batch, before in store_stock.items():
            verify(db.inventory("ST001", batch)[0], before - 1)
        db.equals("""SELECT COUNT(*),SUM(change_qty) FROM ledger_src_sale JOIN stock_ledger USING(ledger_id)
                     WHERE order_no='AT_STORE' AND change_type='销售出库'""", "3\t-3")
        return "3 个售出批次各扣 1 件；3 条流水合计 −3，全部可追到原订单"

    @case(STORE, "F07", "查询交易凭证")
    def _():
        db.equals("""SELECT order_no,items_amount,paid_amount FROM v_order_summary WHERE order_no='AT_STORE'""",
                  "AT_STORE\t178.80\t178.80", "u_cashier")
        db.equals("SELECT COUNT(*) FROM sales_order_item WHERE order_no='AT_STORE'", 2, "u_cashier")
        return "收银员可按订单号读取实收金额及两条商品明细"

    online_before = db.inventory("WH001", MILK_B)
    online_order = "AT_ONLINE"
    online_role = "u_online_app"
    online_pay = call("sp_online_pay", online_order, "AT_PAY_ONLINE", "支付宝", NOW)
    ship = call("sp_online_pick_and_ship", online_order, "EMP012", "AT_DELIVERY", "验收运送", "验收员", NOW)

    @case(ONLINE, "F08・R04・C08", "会员和非会员按身份计价计费")
    def _():
        db.sql(db.place(online_order, "SKU00001", 3, card="AT_FAMILY"), online_role)
        db.sql("INSERT INTO guest_buyer VALUES ('AT_GUEST','验收购买人','00000000003')", online_role)
        db.sql(db.place("AT_GUEST_ORDER", "SKU00012", 1, zone="Z003", card=None, buyer="AT_GUEST",
                        address="杭州市滨江区测试地址"), online_role)
        db.sql(db.place("AT_LOW_PRICE", "SKU00001", 1), online_role)
        db.equals("""SELECT order_no,customer_type,items_amount,shipping_fee,payable_amount
                     FROM v_order_summary WHERE order_no IN ('AT_ONLINE','AT_GUEST_ORDER','AT_LOW_PRICE')
                     ORDER BY order_no""",
                  "AT_GUEST_ORDER\t非会员\t65.90\t15.00\t80.90\nAT_LOW_PRICE\t会员\t39.90\t15.00\t54.90\nAT_ONLINE\t会员\t119.70\t0.00\t119.70", online_role)
        db.sql(call("sp_online_cancel_order", "AT_LOW_PRICE", NOW), online_role)
        db.reject(db.place("AT_XOR", "SKU00001", 1, buyer="AT_GUEST"), 1644, "必须二选一", online_role)
        db.reject(db.place("AT_MEMBER_ONLY", "SKU00002", 1, card=None, buyer="AT_GUEST"),
                  1644, "非会员不可购买", online_role)
        return "会员满 99 元免运；未满 99 元和非会员均为 15 元；身份互斥和会员专享限制有效"

    @case(ONLINE, "F09", "配送范围及地址归区")
    def _():
        address = "杭州市临安区青山湖远郊测试地址"
        db.reject(db.place("AT_OUTSIDE", "SKU00001", 1, zone="Z004", address=address),
                  1644, "地址超区", online_role)
        mismatch = db.raw(db.place("AT_ZONE_MISMATCH", "SKU00001", 1, zone="Z001",
                                   address=address), online_role)
        if mismatch.returncode:
            return "明确超区和地址与区号不一致的请求均被拒绝"
        db.equals("SELECT zone_id,fulfill_location_id FROM sales_order WHERE order_no='AT_ZONE_MISMATCH'",
                  "Z001\tWH001")
        db.sql(call("sp_online_cancel_order", "AT_ZONE_MISMATCH", NOW), online_role)
        return "部分通过", "明确传 Z004 会被拒绝；同一超区地址传入 Z001 时选中 WH001，地址文字需由上游正确归区"

    @case(ONLINE, "F10・R05", "温层和整单单仓选址")
    def _():
        db.reject(db.place("AT_WRONG_TEMP", "SKU00005", 1, zone="Z003"), 1644, "温层要求", online_role)
        db.reject(db.place("AT_SPLIT", "SKU00001", 40, zone="Z002"), 1644, "不支持跨仓拆单", online_role)
        db.sql(db.place("AT_OTHER_WAREHOUSE", "SKU00012", 1, zone="Z002",
                        address="杭州市上城区测试地址"), online_role)
        db.equals("SELECT fulfill_location_id FROM sales_order WHERE order_no='AT_OTHER_WAREHOUSE'", "WH002")
        db.sql(call("sp_online_cancel_order", "AT_OTHER_WAREHOUSE", NOW), online_role)
        return "无冷冻能力的云仓被排除；跨仓合量足够也拒绝拆单；候选仓缺货时选择另一可履约仓"

    @case(ONLINE, "F11", "锁定履约仓并创建待支付订单")
    def _():
        db.equals("""SELECT fulfill_location_id,zone_id,address_snapshot,order_status FROM sales_order
                     WHERE order_no='AT_ONLINE'""", "WH001\tZ001\t杭州市西湖区测试地址\t待支付")
        return "会员单锁定 WH001，记录区域和收货地址快照，进入待支付"

    @case(STOCK, "F12・R06・C06", "预占只减少可售量")
    def _():
        on_hand, reserved, available = online_before
        verify(db.inventory("WH001", MILK_B), (on_hand, reserved + 3, available - 3))
        return f"在库 {on_hand} 不变，预占从 {reserved} 增为 {reserved + 3}，可售从 {available} 降为 {available - 3}"

    @case(ONLINE, "F13", "支付失败记录、幂等重传与成功重试")
    def _():
        failure = call("sp_online_pay_failed", online_order, "AT_PAY_FAIL", "微信支付", NOW)
        stock = db.inventory("WH001", MILK_B)
        db.sql(failure, online_role)
        db.sql(failure, online_role)
        db.equals("""SELECT order_status,payment_status,paid_amount FROM v_order_summary
                     JOIN payment_record USING(order_no) WHERE order_no='AT_ONLINE'""",
                  "待支付\t支付失败\t0.00")
        verify(db.inventory("WH001", MILK_B), stock)
        db.reject(ship, 1644, "已支付", "u_picker")
        db.sql(online_pay, online_role)
        db.sql(failure, online_role)
        db.reject(online_pay, 1644, "待支付", online_role)
        db.reject(call("sp_online_pay_failed", online_order, "AT_EXTRA_FAIL", "支付宝", NOW),
                  1644, "仅待支付的线上订单", online_role)
        db.equals("""SELECT order_status,payment_status,paid_amount FROM v_order_summary
                     JOIN payment_record USING(order_no) WHERE order_no='AT_ONLINE' ORDER BY payment_txn_no""",
                  "已支付\t支付失败\t119.70\n已支付\t支付成功\t119.70")
        return "失败流水重传只记一次，实收 0，订单仍待支付且保留预占；新流水成功后实收 119.70 元"

    @case(STOCK, "F14・R07", "待支付和已支付订单取消")
    def _():
        before = db.inventory("WH002", "B20260920_PAPER_01")
        db.sql(call("sp_online_pay_failed", "AT_GUEST_ORDER", "AT_GUEST_FAIL", "支付宝", NOW), online_role)
        db.sql(call("sp_online_pay", "AT_GUEST_ORDER", "AT_PAY_GUEST", "支付宝", NOW), online_role)
        db.sql(call("sp_online_cancel_order", "AT_GUEST_ORDER", NOW), online_role)
        db.equals("""SELECT order_status,payment_status,reservation_status FROM sales_order
                     JOIN payment_record USING(order_no) JOIN stock_reservation USING(order_no)
                     WHERE order_no='AT_GUEST_ORDER' ORDER BY payment_txn_no""",
                  "已取消\t支付失败\t已释放\n已取消\t已撤销\t已释放")
        db.equals("SELECT order_status FROM sales_order WHERE order_no='AT_LOW_PRICE'", "已取消")
        verify(db.inventory("WH002", "B20260920_PAPER_01"), (before[0], before[1] - 1, before[2] + 1))
        return "待支付与已支付单均可取消；已支付单撤销支付记录、释放库存，实物在库量不变"

    @case(ONLINE, "F15", "拣货记录实际批次")
    def _():
        db.sql(ship, "u_picker")
        db.equals("""SELECT batch_no,sold_qty FROM sales_batch_allocation JOIN batch_inventory USING(stock_item_id)
                     WHERE order_no='AT_ONLINE'""", f"{MILK_B}\t3")
        db.equals("""SELECT GROUP_CONCAT(CONCAT(batch_no,':',sold_qty) ORDER BY batch_no)
                     FROM sales_batch_allocation JOIN batch_inventory USING(stock_item_id)
                     WHERE order_no='SO202612050002' AND line_no=1""", f"{MILK_A}:3,{MILK_B}:2")
        return "新单按预占批次拣出 3 件；基准订单 FEFO 拆为旧批次 3 件和新批次 2 件"

    @case(STOCK, "F16", "出库同时扣在库量与预占")
    def _():
        on_hand, reserved, available = online_before
        verify(db.inventory("WH001", MILK_B), (on_hand - 3, reserved, available - 3))
        db.equals("SELECT reservation_status FROM stock_reservation WHERE order_no='AT_ONLINE'", "已扣减")
        db.equals("""SELECT change_qty FROM stock_ledger JOIN ledger_src_sale USING(ledger_id)
                     WHERE order_no='AT_ONLINE'""", -3)
        db.reject(call("sp_online_cancel_order", online_order, NOW), 1644, "已出库", online_role)
        return "实物在库量和有效预占各扣 3 件，形成出库流水；已出库订单禁止取消"

    @case(ONLINE, "F17", "出库在途及配送送达")
    def _():
        db.equals("""SELECT order_status,delivery_status FROM sales_order JOIN delivery_order USING(order_no)
                     WHERE order_no='AT_ONLINE'""", "已出库\t配送中")
        db.sql(call("sp_confirm_delivery", online_order, NOW), "u_picker")
        db.equals("""SELECT order_status,delivery_status,delivered_at FROM sales_order JOIN delivery_order USING(order_no)
                     WHERE order_no='AT_ONLINE'""", f"已完成\t已送达\t{NOW}")
        return "配送中 → 已送达，记录送达时间，订单完成"

    case(ONLINE, "C01・并发", "双会话争抢最后一件")(db.race)

    procurement_and_returns(suite)


def procurement_and_returns(suite):
    db = suite.db
    case = suite.case
    rice_on_hand = db.inventory("ST001", RICE)[0]
    threshold = rice_on_hand + 4

    @case(STOCK, "F18・R08", "补货阈值与提醒去重")
    def _():
        before = db.sql("SELECT COUNT(*) FROM purchase_order")
        db.sql(f"UPDATE product_sku SET reorder_threshold={threshold} WHERE sku_id='SKU00008'", "u_inventory_mgr")
        generate = f"SET timestamp=UNIX_TIMESTAMP('{NOW}'); " + call("sp_generate_replenishment_alerts", NOW)
        db.sql(generate + generate, "u_inventory_mgr")
        db.equals("""SELECT available_snapshot,threshold_snapshot,alert_status,po_no FROM replenishment_alert
                     WHERE location_id='ST001' AND sku_id='SKU00008' AND alert_status='待处理'""",
                  f"{rice_on_hand}\t{threshold}\t待处理\tNULL")
        db.equals("SELECT COUNT(*) FROM purchase_order", before)
        return f"可售 {rice_on_hand} 件低于阈值 {threshold} 件，重复扫描只留 1 条提醒，采购单数不变"

    @case(STOCK, "F19", "按供货资质与有效协议创建采购单")
    def _():
        role = "u_purchaser"
        db.reject("""INSERT INTO purchase_order VALUES
                  ('AT_BAD_PO','SUP004','ST001','EMP008','2026-12-09 10:00:00','已下单')""",
                  1644, "供应商准入违规", role)
        db.reject("""START TRANSACTION;
                  UPDATE supplier SET admission_status='已准入' WHERE supplier_id='SUP004';
                  INSERT INTO purchase_order VALUES
                  ('AT_BAD_QUAL','SUP004','ST001','EMP008','2026-12-09 10:00:00','已下单');
                  ROLLBACK;""", 1644, "供应商资质违规", role)
        db.sql("""START TRANSACTION;
                  INSERT INTO purchase_order VALUES ('AT_PO','SUP003','ST001','EMP008','2026-12-09 10:00:00','已下单');
                  INSERT INTO purchase_order_item(po_no,line_no,sku_id,order_qty) VALUES ('AT_PO',1,'SKU00008',4);
                  UPDATE replenishment_alert SET alert_status='已转采购',po_no='AT_PO'
                  WHERE location_id='ST001' AND sku_id='SKU00008' AND alert_status='待处理';
                  COMMIT;""", role)
        db.equals("SELECT order_qty,po_status FROM v_po_item_received WHERE po_no='AT_PO'", "4\t已下单", role)
        return "有效供应商建立 4 件采购单并关联提醒；暂停合作及资质失效分别被拒绝"

    def receipt(number, *lines):
        item = int(db.sql("SELECT po_item_id FROM purchase_order_item WHERE po_no='AT_PO'"))
        payload = [{"line_no": idx, "po_item_id": item, "supplier_lot_no": batch or "AT_REJECT_LOT",
                    "received_qty": qty, "measured_storage_condition": temp,
                    "line_result": result, "batch_no": batch,
                    "manufacturer_id": "MFR003", "production_date": DAY, "expiry_date": "2027-12-08"}
                   for idx, (qty, temp, result, batch) in enumerate(lines, 1)]
        return call("sp_receive_goods", number, "AT_PO", "ST001", "EMP006", payload, NOW)

    @case(STOCK, "F20・R09", "到货验收与温层拒收")
    def _():
        role = "u_receiver"
        db.reject(receipt("AT_BAD_TEMP", (1, "冷藏", "合格", "AT_BAD_RICE")),
                  1644, "实测存储条件", role)
        db.equals("SELECT COUNT(*) FROM product_batch WHERE batch_no='AT_BAD_RICE'", 0)
        db.sql(receipt("AT_RECEIPT_1", (2, "常温", "合格", "AT_RICE_1"), (1, "冷藏", "拒收", None)), role)
        db.equals("""SELECT received_location_id,inspection_result FROM goods_receipt
                     WHERE receipt_no='AT_RECEIPT_1'""", "ST001\t部分合格", role)
        db.equals("""SELECT received_qty, measured_storage_condition,line_result,created_batch_no
                     FROM goods_receipt_item WHERE receipt_no='AT_RECEIPT_1' ORDER BY line_no""",
                  "2\t常温\t合格\tAT_RICE_1\n1\t冷藏\t拒收\tNULL", role)
        db.equals("""SELECT po_status,received_qty,rejected_qty,pending_qty FROM v_po_item_received
                     WHERE po_no='AT_PO'""", "部分收货\t2\t1\t2", role)
        return "首批交货合格 2 件、温层不符拒收 1 件；拒收记录没有批次库存"

    @case(STOCK, "F21・C05", "分批入库、超收回滚与提醒解除")
    def _():
        db.reject(receipt("AT_OVER_RECEIVE", (3, "常温", "合格", "AT_RICE_OVER")),
                  1644, "采购超收违规", "u_receiver")
        db.equals("SELECT COUNT(*) FROM product_batch WHERE batch_no='AT_RICE_OVER'", 0)
        db.sql(receipt("AT_RECEIPT_2", (2, "常温", "合格", "AT_RICE_2")), "u_receiver")
        db.equals("SELECT po_status,received_qty,pending_qty FROM v_po_item_received WHERE po_no='AT_PO'",
                  "已完成\t4\t0")
        db.equals("""SELECT COUNT(*),SUM(change_qty) FROM ledger_src_receipt JOIN stock_ledger USING(ledger_id)
                     WHERE receipt_no IN ('AT_RECEIPT_1','AT_RECEIPT_2') AND change_type='收货入库'""", "2\t4")
        db.equals("SELECT alert_status FROM replenishment_alert WHERE po_no='AT_PO'", "已解除")
        for batch in ("AT_RICE_1", "AT_RICE_2"):
            verify(db.inventory("ST001", batch), (2, 0, 2))
        return "两批合格品各 2 件，建档、入库和流水一致；超收事务回滚，收满后提醒解除"

    @case(STOCK, "库存・追溯", "盘点调整和批次正反向追溯")
    def _():
        db.sql(call("sp_stock_adjustment", "AT_ADJUST", "ST001", "EMP005", "盘点盘亏", "验收盘点",
                    [{"batch_no": "AT_RICE_2", "change_qty": -1}], NOW), "u_inventory_mgr")
        verify(db.inventory("ST001", "AT_RICE_2"), (1, 0, 1))
        db.equals("""SELECT DISTINCT po_no,receipt_no,supplier_id FROM v_batch_trace_backward
                     WHERE batch_no='AT_RICE_2'""", "AT_PO\tAT_RECEIPT_2\tSUP003", "u_inventory_mgr")
        db.equals("""SELECT COUNT(*) FROM v_batch_trace_forward
                     WHERE batch_no='B20261201_MILK_A' AND order_no='AT_STORE'""", 1, "u_inventory_mgr")
        return "盘亏 1 件留有调整流水；批次可反查采购与供应商，也可正查受影响订单"

    after_sales = "u_after_sales"
    online_order = "AT_ONLINE"
    online_refund = call("sp_refund_return", "AT_RF_ON", "AT_RET_ON", "AT_PAY_ONLINE", "EMP015", NOW)
    online_before = db.inventory("WH001", MILK_B)[0]

    @case(SERVICE, "F22・R10・C03", "线上退货申请、时限和累计数量")
    def _():
        role = "u_online_app"
        db.reject(db.returns(online_order, "AT_RET_LATE", qty=1, at="2027-01-09 10:00:00"),
                  1644, "退货超期", role)
        db.sql(db.returns(online_order, "AT_RET_ON", qty=1), role)
        db.reject(db.returns(online_order, "AT_RET_TOOMANY", qty=3), 1644, "退货超量", role)
        db.equals("""SELECT order_status,return_status,requested_qty FROM sales_order JOIN return_order USING(order_no)
                     JOIN return_item USING(return_no) WHERE return_no='AT_RET_ON'""", "退货中\t待审核\t1")
        return "第 31 天申请被拒；本单售出 3 件、已有 1 件待审核时，再申请 3 件被拦截"

    @case(SERVICE, "F23・R11", "线上审核通过和带原因驳回")
    def _():
        db.sql(call("sp_review_return", "AT_RET_ON", "EMP015", "通过", None), after_sales)
        db.sql(db.returns(online_order, "AT_RET_REJECT", qty=1), "u_online_app")
        db.reject(call("sp_review_return", "AT_RET_REJECT", "EMP015", "驳回", ""),
                  1644, "必须填写具体驳回原因", after_sales)
        db.sql(call("sp_review_return", "AT_RET_REJECT", "EMP015", "驳回", "未满足受理条件"), after_sales)
        db.equals("""SELECT return_status,reject_reason FROM return_order
                     WHERE return_no IN ('AT_RET_ON','AT_RET_REJECT') ORDER BY return_no""",
                  "待寄回\tNULL\n已驳回\t未满足受理条件")
        return "一笔通过进入待寄回，另一笔驳回保留具体原因"

    @case(SERVICE, "F24・R13", "线上退货签收和质检")
    def _():
        inspect = call("sp_receive_return_qc", "AT_RET_ON", "WH001", "EMP014",
                       [qc(1, 1, "完好可售", "重新入库")], None)
        db.reject(inspect, 1644, "必须先签收", "u_receiver")
        db.sql(call("sp_receive_return_qc", "AT_RET_ON", "WH001", "EMP014", None, NOW), "u_receiver")
        db.equals("""SELECT receive_location_id,signed_at,return_status FROM return_order
                     WHERE return_no='AT_RET_ON'""", f"WH001\t{NOW}\t已签收待质检")
        db.reject(online_refund, 1644, "待退款", after_sales)
        db.sql(inspect, "u_receiver")
        db.equals("""SELECT receive_location_id, signed_at, qc_result, disposal_method, return_status
                     FROM return_order JOIN return_item USING(return_no) WHERE return_no='AT_RET_ON'""",
                  f"WH001\t{NOW}\t完好可售\t重新入库\t待退款")
        return "签收先转为已签收待质检；质检前退款被拒，完整质检提交后进入待退款并保留签收时间"

    @case(SERVICE, "F25・R14・C04", "线上退款原路且不超过实付")
    def _():
        db.reject(call("sp_refund_return", "AT_RF_WRONG", "AT_RET_ON", "AT_STORE_PAY", "EMP015", NOW),
                  1644, "原路退款违规", after_sales)
        db.reject("""START TRANSACTION; INSERT INTO refund_record
                     VALUES ('AT_RF_OVER','AT_RET_ON','AT_PAY_ONLINE','EMP015',120,'2026-12-09 10:00:00','退款成功');
                     ROLLBACK;""", 1644, "累计退款金额超过该笔支付金额")
        db.sql(online_refund, after_sales)
        db.equals("""SELECT payment_txn_no,payment_method,r.amount,refund_status
                     FROM refund_record AS r JOIN payment_record USING(payment_txn_no)
                     WHERE refund_no='AT_RF_ON'""", "AT_PAY_ONLINE\t支付宝\t39.90\t退款成功")
        db.reject(online_refund, 1644, "待退款", after_sales)
        return "实付 119.70 元，原支付宝流水退 39.90 元；错误流水、超实付和重复结算均被拒"

    @case(STOCK, "F26", "线上完好退货回库")
    def _():
        verify(db.inventory("WH001", MILK_B)[0], online_before + 1)
        db.equals("""SELECT change_type,change_qty FROM stock_ledger JOIN ledger_src_return USING(ledger_id)
                     JOIN return_item USING(return_item_id) WHERE return_no='AT_RET_ON'""", "退货入库\t1")
        return "完好退回的原批次增加 1 件，流水可追到退货单"

    @case(SERVICE, "F24 边界", "线上质检必须逐行完整且有效")
    def _():
        number = "AT_RET_NO_QC"
        db.sql(db.returns("SO202612050002", number), "u_online_app")
        db.sql(call("sp_review_return", number, "EMP015", "通过", None), after_sales)
        db.sql(call("sp_receive_return_qc", number, "WH001", "EMP014", None, NOW), "u_receiver")
        db.equals("SELECT COUNT(*) FROM return_item WHERE return_no='AT_RET_NO_QC'", 3)
        complete = [qc(i, 1, "完好可售", "重新入库") for i in range(1, 4)]
        invalid = [
            ([], "完整质检结果"),
            (complete[:2], "完整质检结果"),
            ([*complete[:2], complete[0]], "有效质检结果"),
            ([*complete[:2], qc(99, 1, "完好可售", "重新入库")], "有效质检结果"),
            ([*complete[:2], qc(3, 1, None, "重新入库")], "有效质检结果"),
            ([*complete[:2], qc(3, 999, "完好可售", "重新入库")], "有效质检结果"),
            ([qc(i, 0, "完好可售", "重新入库") for i in range(1, 4)], "至少要有一件"),
        ]
        for payload, message in invalid:
            db.reject(call("sp_receive_return_qc", number, "WH001", "EMP014", payload, None),
                      1644, message, "u_receiver")
        db.equals("SELECT return_status FROM return_order WHERE return_no='AT_RET_NO_QC'", "已签收待质检")
        db.equals("""SELECT COUNT(approved_qty),COUNT(qc_result),COUNT(disposal_method)
                     FROM return_item WHERE return_no='AT_RET_NO_QC'""", "0\t0\t0")
        db.sql(call("sp_receive_return_qc", number, "WH001", "EMP014", complete, None), "u_receiver")
        db.equals("SELECT return_status FROM return_order WHERE return_no='AT_RET_NO_QC'", "待退款")
        return "空、缺行、重复行、陌生行、缺字段及数量无效均被拒，三行齐全后才进入待退款"

    @case(SERVICE, "F27", "按凭证订单号与会员卡查原单")
    def _():
        db.equals("""SELECT order_no,card_no FROM v_order_summary
                     WHERE order_no='AT_STORE' AND order_channel='线下门店'""", "AT_STORE\tAT_CARD", "u_cashier")
        db.equals("""SELECT order_no FROM v_order_summary WHERE card_no='AT_CARD' AND order_channel='线下门店'
                     AND order_no='AT_STORE'""", "AT_STORE", "u_cashier")
        return "用收银员账号按订单号及会员卡均查到原单"

    before_offline_return = {batch: db.inventory("ST001", batch)[0] for batch in (MILK_A, MILK_B, RICE)}

    @case(SERVICE, "F28・R12・C07", "门店现场查验、单品和整单退货")
    def _():
        role = "u_cashier"
        db.sql(db.returns("AT_STORE", "AT_RET_STORE", location="ST001"), role)
        db.equals("SELECT return_status FROM return_order WHERE return_no='AT_RET_STORE'", "待查验")
        db.sql(call("sp_store_inspect_return", "AT_RET_STORE", "ST001", "EMP003", "通过", None,
                    [qc(1, 1, "质量问题", "报损销毁"), qc(2, 1, "完好可售", "门店上架"),
                     qc(3, 1, "完好可售", "门店上架")], NOW), role)
        db.equals("""SELECT order_status,return_status,COUNT(*),SUM(approved_qty) FROM sales_order
                     JOIN return_order USING(order_no) JOIN return_item USING(return_no)
                     WHERE return_no='AT_RET_STORE' GROUP BY order_status,return_status""",
                  "退货中\t待退款\t3\t3")
        db.equals("""SELECT order_status,return_status FROM sales_order JOIN return_order USING(order_no)
                     WHERE return_no='RO202612060001'""", "已完成\t已结算")
        return "整单 2 条商品明细、3 个批次全部查验；已有单品退货结算后原单仍为已完成"

    @case(SERVICE, "F29", "线下整单原路退款与分摊")
    def _():
        db.sql(call("sp_refund_return", "AT_RF_STORE", "AT_RET_STORE", "AT_STORE_PAY", "EMP007", NOW), after_sales)
        db.equals("""SELECT r.amount,payment_method,order_status,return_status FROM refund_record AS r
                     JOIN payment_record USING(payment_txn_no) JOIN return_order USING(return_no)
                     JOIN sales_order ON sales_order.order_no=return_order.order_no
                     WHERE refund_no='AT_RF_STORE'""", "178.80\t微信支付\t已退货\t已结算")
        db.equals("SELECT COUNT(*),SUM(allocated_amount) FROM refund_allocation WHERE refund_no='AT_RF_STORE'",
                  "3\t178.80")
        return "微信原流水退款 178.80 元，3 条分摊金额对账一致，整单状态置为已退货"

    @case(STOCK, "F30", "线下退回商品上架或报损")
    def _():
        for batch, before in before_offline_return.items():
            verify(db.inventory("ST001", batch)[0], before + int(batch != MILK_A))
        db.equals("""SELECT change_type,SUM(change_qty) FROM stock_ledger JOIN ledger_src_return USING(ledger_id)
                     JOIN return_item USING(return_item_id) WHERE return_no='AT_RET_STORE'
                     GROUP BY change_type ORDER BY SUM(change_qty)""", "退货报损\t-1\n退货入库\t3")
        return "完好商品各上架 1 件；损坏批次入库与报损相抵，库存净增 0"

    @case(SERVICE, "F31", "岗位最小权限与列权限")
    def _():
        db.reject("SELECT COUNT(*) FROM refund_record", 1142, "command denied", "u_cashier")
        db.reject(online_refund, 1370, "execute command denied", "u_cashier")
        db.reject("SELECT COUNT(*) FROM member", 1142, "command denied", "u_ops_manager")
        db.reject("UPDATE product_sku SET member_price=1.00", 1142, "command denied", "u_ops_manager")
        db.reject("UPDATE batch_inventory SET on_hand_qty=9999 WHERE stock_item_id=1",
                  1143, "command denied", "u_inventory_mgr")
        db.sql("""START TRANSACTION; UPDATE batch_inventory SET batch_status='质量冻结'
                  WHERE stock_item_id=1; ROLLBACK;""", "u_inventory_mgr")
        return "5 项越权均被拒；库存管理员可变更冻结状态；会籍、结账、采购、履约和售后均使用相应岗位账号执行"

    @case(SERVICE, "F32", "经营汇总与原始账单核对")
    def _():
        role = "u_ops_manager"
        db.equals(f"""SELECT order_count,total_paid_amount,total_refunded_amount,total_net_revenue
                      FROM v_mgr_channel_sales_daily WHERE sales_date='{DAY}' AND order_channel='线下门店'
                      AND fulfill_location_id='ST001' AND customer_type='会员'""", "1\t178.80\t178.80\t0.00", role)
        db.equals(f"""SELECT order_count,total_paid_amount,total_refunded_amount,total_net_revenue
                      FROM v_mgr_channel_sales_daily WHERE sales_date='{DAY}' AND order_channel='线上云仓'
                      AND fulfill_location_id='WH001' AND customer_type='会员'""", "1\t119.70\t39.90\t79.80", role)
        qty = db.sql("""SELECT SUM(s.quantity) FROM sales_order_item AS s JOIN sales_order AS o USING(order_no)
                     WHERE s.sku_id='SKU00001' AND o.order_status NOT IN ('待支付','已取消')""")
        db.equals("SELECT total_sold_qty FROM v_mgr_sku_return_rate WHERE sku_id='SKU00001'", qty, role)
        return "门店净收 0.00 元，线上净收 79.80 元；取消单排除，SKU 销量与订单明细匹配"

def run_expanded_cases(suite):
    db = suite.db
    case = suite.case
    app = "u_online_app"
    cashier = "u_cashier"

    @case(MEMBER, "F01 有效期", "会籍首末日、跨周期与挂失")
    def _():
        db.equals("""SELECT fn_is_card_valid('AT_CARD','2025-12-08'), fn_is_card_valid('AT_CARD','2025-12-09'),
                     fn_is_card_valid('AT_FAMILY','2026-12-08'), fn_is_card_valid('AT_FAMILY','2026-12-09'),
                     fn_is_card_valid('AT_CARD','2027-12-08'), fn_is_card_valid('AT_CARD','2027-12-09')""",
                  "0\t1\t1\t1\t1\t0", cashier)
        db.equals(f"""START TRANSACTION; UPDATE member_card SET card_status='挂失' WHERE card_no='AT_FAMILY';
                     SELECT fn_is_card_valid('AT_FAMILY','{DAY}'),fn_is_card_valid('AT_CARD','{DAY}'); ROLLBACK;""",
                  "0\t1", "u_membership_clerk")
        return "周期首日和末日有效，周期外失效；亲友卡挂失后主卡仍有效"

    @case(MEMBER, "F02 失败回滚", "无效经办人办卡回滚")
    def _():
        db.reject(call("sp_open_membership", "AT_BAD_MEMBER", "验收会员", "00000000009",
                       "AT_BAD_CARD", "ST001", "EMP003", "普通会籍", "AT_BAD_FEE", 260, NOW),
                  1644, "会籍业务员", "u_membership_clerk")
        db.equals("""SELECT (SELECT COUNT(*) FROM member WHERE member_id='AT_BAD_MEMBER'),
                            (SELECT COUNT(*) FROM member_card WHERE card_no='AT_BAD_CARD'),
                            (SELECT COUNT(*) FROM membership_payment WHERE payment_no='AT_BAD_FEE')""", "0\t0\t0")
        return "办卡后段校验拒绝了无效经办人，会员、卡和缴费均未落库"

    @case(STORE, "线下批量样本", "32 笔门店结账与独立对账")
    def _():
        batches = (MILK_A, RICE)
        before = {batch: db.inventory("ST001", batch)[0] for batch in batches}
        for number in range(32):
            batch = batches[number % 2]
            sku = "SKU00001" if batch == MILK_A else "SKU00008"
            card = "AT_CARD" if number % 4 < 2 else "AT_FAMILY"
            db.sql(db.checkout(f"AT_BST_{number:02d}", [line(1, sku, (batch, 1))], card=card), cashier)
        db.equals("""SELECT COUNT(*), COUNT(DISTINCT card_no), SUM(paid_amount) FROM v_order_summary
                     WHERE LEFT(order_no,7)='AT_BST_' AND order_status='已完成'""", "32\t2\t2222.40")
        db.equals("""SELECT COUNT(*),SUM(change_qty) FROM stock_ledger JOIN ledger_src_sale USING(ledger_id)
                     WHERE LEFT(order_no,7)='AT_BST_'""", "32\t-32")
        for batch, quantity in before.items():
            verify(db.inventory("ST001", batch)[0], quantity - 16)
        return "32 笔、主卡和亲友卡各 16 笔，实收合计 2222.40 元，两个销售批次各扣 16 件"

    @case(STORE, "F04 订单去重", "重复提交同一门店订单")
    def _():
        db.reject(db.checkout("AT_BST_00", [line(1, "SKU00001", (MILK_A, 1))]),
                  1062, "Duplicate entry", cashier)
        db.equals("SELECT COUNT(*) FROM payment_record WHERE order_no='AT_BST_00'", 1)
        db.equals("SELECT COUNT(*) FROM ledger_src_sale WHERE order_no='AT_BST_00'", 1)
        return "订单编号重复时，支付和销售库存流水各只保留一笔"

    @case(STORE, "F04 未知商品", "门店混入未知商品需整单拒绝")
    def _():
        items = [line(1, "SKU00008", (RICE, 1))]
        items.append({"line_no": 2, "sku_id": "UNKNOWN_SKU", "qty": 1, "batches": []})
        result = db.raw(db.checkout("AT_BAD_STORE", items), cashier)
        detail = db.sql("""SELECT COUNT(*), COALESCE(SUM(paid_amount),0.00) FROM v_order_summary
                           WHERE order_no='AT_BAD_STORE'""")
        if result.returncode:
            verify(detail, "0\t0.00")
            return "未知商品触发整单回滚，订单和收款均未落库"
        return "未通过", f"两行提交中有一个未知 SKU，系统仍写入订单并收款。订单数、实收金额为 {detail.split()}"

    @case(ONLINE, "线上批量样本", "两仓 48 笔订单覆盖四条支付与配送路径")
    def _():
        locations = (
            ("WH001", "Z001", "杭州市西湖区验收地址", "SKU00008", "EMP012", RICE, 9900, 11500),
            ("WH002", "Z003", "杭州市滨江区验收地址", "SKU00012", "EMP016",
             "B20260920_PAPER_01", 5690, 6590),
        )
        stock = {(entry[0], entry[5]): db.inventory(entry[0], entry[5]) for entry in locations}
        shipped_qty = dict.fromkeys(stock, 0)
        expected = []
        for number in range(48):
            loc, zone, address, sku, picker, batch, member_price, guest_price = locations[(number // 4) % 2]
            order = f"AT_BON_{number:02d}"
            member = number % 3 != 0
            qty = 1 + (number // 8) % 2
            action = number % 4
            db.sql(db.place(order, sku, qty, zone=zone, address=address,
                            card="AT_CARD" if member else None, buyer=None if member else "AT_GUEST"), app)
            if action == 1:
                db.sql(call("sp_online_pay_failed", order, f"{order}_F", "支付宝", NOW), app)
            if action >= 2:
                db.sql(call("sp_online_pay", order, f"{order}_P", "支付宝", NOW), app)
            if action == 3:
                db.sql(call("sp_online_pick_and_ship", order, picker, f"{order}_D", "验收运送", "验收员", NOW)
                       + call("sp_confirm_delivery", order, NOW), "u_picker")
                shipped_qty[loc, batch] += qty
            else:
                db.sql(call("sp_online_cancel_order", order, NOW), app)
            price = (member_price if member else guest_price) * qty
            payable = price + (0 if member and price >= 9900 else 1500)
            paid = payable if action == 3 else 0
            expected.append(f"{order}\t{loc}\t{'已完成' if action == 3 else '已取消'}\t{paid}")
        db.equals("""SELECT order_no,fulfill_location_id,order_status,CAST(paid_amount*100 AS UNSIGNED)
                     FROM v_order_summary WHERE LEFT(order_no,7)='AT_BON_' ORDER BY order_no""", "\n".join(expected))
        db.equals("""SELECT COUNT(*) FROM stock_reservation WHERE LEFT(order_no,7)='AT_BON_'
                     AND reservation_status='有效'""", 0)
        db.equals("""SELECT payment_status,COUNT(*) FROM payment_record
                     WHERE LEFT(order_no,7)='AT_BON_' GROUP BY payment_status ORDER BY MIN(payment_txn_no)""",
                  "支付失败\t12\n已撤销\t12\n支付成功\t12")
        for (loc, batch), (on_hand, reserved, available) in stock.items():
            sold = shipped_qty[loc, batch]
            verify(db.inventory(loc, batch), (on_hand - sold, reserved, available - sold))
        return "两仓各 24 单，48 单逐笔核对金额和状态。12 单配送、36 单取消，库存只扣已发货数量"

    @case(ONLINE, "F11 下单边界", "空单、零数量和不存在的 SKU 全部回滚")
    def _():
        db.reject(db.place("AT_EMPTY_ORDER", "SKU00008", 1, items=[]), 1644, "清单不能为空", app)
        db.reject(db.place("AT_ZERO_ORDER", "SKU00008", 0), 3819, "chk_soi_qty", app)
        db.reject(db.place("AT_UNAVAILABLE", "UNKNOWN_SKU", 1), 1644, "选仓失败", app)
        db.equals("""SELECT COUNT(*) FROM sales_order WHERE order_no
                     IN ('AT_EMPTY_ORDER','AT_ZERO_ORDER','AT_UNAVAILABLE')""", 0)
        return "三个无效请求均被拒，订单没有落库"

    @case(ONLINE, "F10 整单库存", "同 SKU 多行按总需求选仓")
    def _():
        available = db.inventory("WH001", MILK_B)[2]
        items = [{"line_no": 1, "sku_id": "SKU00001", "qty": available},
                 {"line_no": 2, "sku_id": "SKU00001", "qty": 1}]
        db.reject(db.place("AT_DUP_SKU_OVER", "SKU00001", 1, items=items), 1644, "单仓可售库存不足", app)
        db.equals("SELECT COUNT(*) FROM stock_reservation WHERE order_no='AT_DUP_SKU_OVER'", 0)
        items[0]["qty"] -= 1
        db.sql(db.place("AT_DUP_SKU_EXACT", "SKU00001", 1, items=items), app)
        db.equals("""SELECT COUNT(DISTINCT line_no),SUM(reserved_qty) FROM stock_reservation
                     WHERE order_no='AT_DUP_SKU_EXACT' AND reservation_status='有效'""", f"2\t{available}")
        db.sql(call("sp_online_cancel_order", "AT_DUP_SKU_EXACT", NOW), app)
        return f"两行合计超过库存 1 件时全单拒绝，合计正好 {available} 件时成功预占"

    for repetition in range(2):
        for workers in (2, 4, 8, 12):
            prefix = f"AT_PEAK_{repetition}_{workers}"
            case(ONLINE, f"并发 {workers}×{repetition + 1}", f"{workers} 会话抢最后一件，第 {repetition + 1} 轮")(
                lambda prefix=prefix, workers=workers: db.race(prefix, workers)
            )

    @case(ONLINE, "并发 多件", "12 个会话各买 2 件，争抢 6 件可售库存")
    def _():
        before = db.inventory("WH001", MILK_B)
        db.sql(db.place("AT_HELD_MILK", "SKU00001", before[2] - 6), app)
        try:
            return db.race("AT_MULTI_RACE", 12, sku="SKU00001", batch=MILK_B, qty=2)
        finally:
            db.sql(call("sp_online_cancel_order", "AT_HELD_MILK", NOW), app)
            verify(db.inventory("WH001", MILK_B), before)

    expanded_payment_stock_and_returns(suite)


def expanded_payment_stock_and_returns(suite):
    db = suite.db
    case = suite.case
    app = "u_online_app"
    manager = "u_inventory_mgr"
    receiver = "u_receiver"
    after_sales = "u_after_sales"

    @case(ONLINE, "F13 流水冲突", "跨订单及跨结果复用支付流水")
    def _():
        for order in ("AT_PAY_X", "AT_PAY_Y"):
            db.sql(db.place(order, "SKU00008", 1), app)
        db.sql(call("sp_online_pay_failed", "AT_PAY_X", "AT_SHARED_PAY", "微信支付", NOW), app)
        db.reject(call("sp_online_pay_failed", "AT_PAY_Y", "AT_SHARED_PAY", "微信支付", NOW),
                  1062, "Duplicate entry", app)
        db.reject(call("sp_online_pay", "AT_PAY_X", "AT_SHARED_PAY", "微信支付", NOW),
                  1062, "Duplicate entry", app)
        db.equals("""SELECT order_no,payment_status FROM payment_record
                     WHERE payment_txn_no='AT_SHARED_PAY'""", "AT_PAY_X\t支付失败")
        db.equals("""SELECT COUNT(*) FROM sales_order WHERE order_no IN ('AT_PAY_X','AT_PAY_Y')
                     AND order_status='待支付'""", 2)
        for order in ("AT_PAY_X", "AT_PAY_Y"):
            db.sql(call("sp_online_cancel_order", order, NOW), app)
        db.equals("SELECT payment_status FROM payment_record WHERE payment_txn_no='AT_SHARED_PAY'", "支付失败")
        return "重复号不能跨订单使用，也不能将失败流水改记为成功；取消后保留原失败记录"

    @case(ONLINE, "F14 支付时序", "支付与取消的两种先后顺序")
    def _():
        before = db.inventory("WH001", RICE)
        for order in ("AT_PAY_THEN_CANCEL", "AT_CANCEL_THEN_PAY"):
            db.sql(db.place(order, "SKU00008", 1), app)
        db.sql(call("sp_online_pay", "AT_PAY_THEN_CANCEL", "AT_PAY_FIRST", "支付宝", NOW)
               + call("sp_online_cancel_order", "AT_PAY_THEN_CANCEL", NOW), app)
        db.sql(call("sp_online_cancel_order", "AT_CANCEL_THEN_PAY", NOW), app)
        db.reject(call("sp_online_pay", "AT_CANCEL_THEN_PAY", "AT_PAY_LATE", "支付宝", NOW),
                  1644, "待支付", app)
        db.equals("SELECT payment_status FROM payment_record WHERE payment_txn_no='AT_PAY_FIRST'", "已撤销")
        db.equals("SELECT COUNT(*) FROM payment_record WHERE payment_txn_no='AT_PAY_LATE'", 0)
        db.equals("""SELECT COUNT(*) FROM stock_reservation
                     WHERE order_no IN ('AT_PAY_THEN_CANCEL','AT_CANCEL_THEN_PAY')
                     AND reservation_status='已释放'""", 2)
        verify(db.inventory("WH001", RICE), before)
        return "先支付后取消时撤销支付；先取消时拒绝迟到的支付，两单均释放预占"

    @case(STOCK, "F10 批次边界", "到期日、冻结和解冻对可售量的影响")
    def _():
        db.equals("""SELECT fn_get_warehouse_sku_available('WH002','SKU00001','2026-12-18'),
                     fn_get_warehouse_sku_available('WH002','SKU00001','2026-12-19')""", "35\t0")
        before = db.inventory("WH002", "B20260920_PAPER_01")
        try:
            db.sql("""UPDATE batch_inventory SET batch_status='质量冻结'
                      WHERE location_id='WH002' AND batch_no='B20260920_PAPER_01'""", manager)
            db.reject(db.place("AT_FROZEN_ORDER", "SKU00012", 1, zone="Z003",
                              address="杭州市滨江区验收地址"), 1644, "库存不足", app)
            verify(db.inventory("WH002", "B20260920_PAPER_01"), before)
        finally:
            db.sql("""UPDATE batch_inventory SET batch_status='正常可售'
                      WHERE location_id='WH002' AND batch_no='B20260920_PAPER_01'""", manager)
        db.sql(db.place("AT_THAW_ORDER", "SKU00012", 1, zone="Z003", address="杭州市滨江区验收地址")
               + call("sp_online_cancel_order", "AT_THAW_ORDER", NOW), app)
        return "有效期末日可售，次日为 0；冻结批次不可下单，解冻恢复可售"

    @case(STOCK, "F18 阈值", "等于阈值和低一件时的补货提醒")
    def _():
        qty = int(db.sql(f"SELECT fn_get_warehouse_sku_available('ST001','SKU00008','{DAY}')"))
        alerts = """SELECT COUNT(*) FROM replenishment_alert
                    WHERE location_id='ST001' AND sku_id='SKU00008' AND alert_status='待处理'"""
        generate = f"SET timestamp=UNIX_TIMESTAMP('{NOW}'); " + call("sp_generate_replenishment_alerts", NOW)
        before = int(db.sql(alerts))
        for threshold, extra_alert in ((qty, 0), (qty + 1, 1)):
            db.sql(f"UPDATE product_sku SET reorder_threshold={threshold} WHERE sku_id='SKU00008'", manager)
            db.sql(generate, manager)
            db.equals(alerts, before + extra_alert)
        return f"可售量 {qty} 件等于阈值时没有新增提醒，阈值提高到 {qty + 1} 件时新增一条"

    @case(SERVICE, "F22 第30天", "退货期限含第 30 天")
    def _():
        db.reject(db.returns("AT_BON_03", "AT_DAY_31", qty=1, at="2027-01-09 10:00:00"),
                  1644, "退货超期", app)
        db.sql(db.returns("AT_BON_03", "AT_DAY_30", qty=1, at="2027-01-08 10:00:00"), app)
        db.equals("SELECT return_status FROM return_order WHERE return_no='AT_DAY_30'", "待审核")
        return "成交后第 30 天可提交，第 31 天被拒"

    @case(SERVICE, "F22 早于成交", "退货申请时间不得早于原单")
    def _():
        result = db.raw(db.returns("AT_BON_07", "AT_RET_EARLY", qty=1, at="2026-12-08 10:00:00"), app)
        record = db.sql("""SELECT r.applied_at,s.ordered_at,r.return_status
                           FROM return_order AS r JOIN sales_order AS s USING(order_no)
                           WHERE r.return_no='AT_RET_EARLY'""")
        if result.returncode:
            verify(record, "")
            return "成交之前的申请被拒"
        return "未通过", f"申请时间、成交时间和退货状态为 {record.replace(chr(9), ' / ')}"

    @case(SERVICE, "F24 提交边界", "签收重传、地点、类型和处置一致性")
    def _():
        number = "AT_QC_EXT"
        db.sql(db.returns("AT_BON_11", number, qty=1), app)
        db.sql(call("sp_review_return", number, "EMP015", "通过", None), after_sales)
        db.sql(call("sp_receive_return_qc", number, "WH001", "EMP014", None, NOW)
               + call("sp_receive_return_qc", number, "WH001", "EMP014", None, "2026-12-09 11:00:00"), receiver)
        db.reject(call("sp_receive_return_qc", number, "WH002", "EMP018",
                       [qc(1, 1, "完好可售", "重新入库")], None), 1644, "与签收地点一致", receiver)
        for invalid_qty in ("1", 0.5):
            db.reject(call("sp_receive_return_qc", number, "WH001", "EMP014",
                           [qc(1, invalid_qty, "完好可售", "重新入库")], None), 1644, "有效质检结果", receiver)
        db.reject(call("sp_receive_return_qc", number, "WH001", "EMP014",
                       [qc(1, 1, "包装破损", "重新入库")], None), 3819, "chk_ri_qc_disposal_match", receiver)
        db.equals("""SELECT signed_at,return_status,approved_qty FROM return_order JOIN return_item USING(return_no)
                     WHERE return_no='AT_QC_EXT'""", f"{NOW}\t已签收待质检\tNULL")
        db.sql(call("sp_receive_return_qc", number, "WH001", "EMP014",
                    [qc(1, 1, "包装破损", "报损销毁")], None), receiver)
        db.equals("SELECT return_status FROM return_order WHERE return_no='AT_QC_EXT'", "待退款")
        return "重复签收保留原时间，错误地点、字符串或小数数量、破损品重新入库均被拒"

    @case(STOCK, "全库审计", "扩大样本后的库存、销售批次及支付退款对账")
    def _():
        db.equals("""SELECT (SELECT COUNT(*) FROM v_audit_ledger_source),
                    (SELECT COUNT(*) FROM v_audit_on_hand),
                    (SELECT COUNT(*) FROM v_batch_inventory_available
                     WHERE reserved_qty>on_hand_qty OR on_hand_qty<0 OR reserved_qty<0 OR available_qty<0),
                    (SELECT COUNT(*) FROM v_order_summary
                     WHERE refunded_amount>paid_amount OR (order_status='已取消' AND paid_amount>0)),
                    (SELECT COUNT(*) FROM sales_order_item AS i JOIN sales_order AS o USING(order_no)
                     WHERE o.order_status IN ('已出库','已完成','退货中','已退货')
                     AND i.quantity <> COALESCE((SELECT SUM(a.sold_qty) FROM sales_batch_allocation AS a
                         WHERE a.order_no=i.order_no AND a.line_no=i.line_no),0))""", "0\t0\t0\t0\t0")
        return "流水来源、库存对账、库存限额、退款实付和已履约销售批次数量的异常数各为 0"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--defaults-file", type=Path, required=True, help="本机隔离实例的 MySQL 客户端选项文件")
    parser.add_argument("--expected-port", type=int, required=True, help="核对隔离实例端口")
    args = parser.parse_args()
    db = Database(args.defaults_file.resolve(strict=True))
    port, socket, host = db.sql("SELECT @@port,@@socket,@@bind_address", database=None).split("\t")
    if (int(port), host) != (args.expected_port, "127.0.0.1") or int(port) == 3306:
        parser.error(f"需要单独的回环测试实例，实测为 {host}:{port}")
    if db.sql("SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='sams_ops_acceptance'", database=None) != "0":
        parser.error("实例已有验收记录。请使用另一套刚初始化并装载 02–06 脚本的测试实例。")
    db.equals("SELECT COUNT(*) FROM sales_order WHERE order_no LIKE 'AT!_%' ESCAPE '!'", 0)
    db.equals("SELECT COUNT(*) FROM product_sku", 12)
    db.sql("""CREATE DATABASE sams_ops_acceptance CHARACTER SET utf8mb4;
              CREATE TABLE sams_ops_acceptance.results (
                  seq INT PRIMARY KEY, module VARCHAR(30) NOT NULL, requirement VARCHAR(24) NOT NULL,
                  scenario VARCHAR(90) NOT NULL, outcome VARCHAR(12) NOT NULL, evidence TEXT NOT NULL
              );""")
    source = (HERE / "06_security_roles_grants.sql").read_text()
    accounts = re.findall(r"CREATE\s+USER\s+'(u_\w+)'@'localhost'\s+IDENTIFIED BY\s+'([^']+)'", source, re.I)
    with ExitStack() as stack:
        for user, password in accounts:
            config = stack.enter_context(NamedTemporaryFile(mode="w", encoding="utf-8"))
            config.write(f'[client]\nuser={user}\npassword="{password}"\nsocket="{socket}"\ndefault-character-set=utf8mb4\n')
            config.flush()
            db.accounts[user] = config.name
        suite = Suite(db)
        run_cases(suite)
        run_expanded_cases(suite)
        suite.save()
    print(db.sql("""SELECT outcome,COUNT(*) FROM sams_ops_acceptance.results GROUP BY outcome ORDER BY outcome"""))
    return 1 if any(row[4] != "通过" for row in suite.results) else 0


if __name__ == "__main__":
    raise SystemExit(main())
