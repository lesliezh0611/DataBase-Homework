-- ============================================================================
-- 浙江大学《分布式文件系统及数据库技术》第一次大作业 · 第4章 数据库系统实现
-- 脚本名称：05_queries_and_dml.sql
-- 目标 DBMS：MySQL 8.0+
-- 说明：对照 Lecture 3、Lecture 4 与 Lecture 10 教学规范，覆盖：
--   Part A. 12 个核心业务查询（多表连接、GROUP BY/HAVING、外连接补零、EXISTS、CTE、窗口函数、正反向批次追溯）
--   Part B. 规范的 INSERT / UPDATE / DELETE 数据操纵（DML）业务演示（含商品调价不影响历史成交快照验证）
--   Part C. 12 组反向异常拦截测试用例（用存储过程捕获预期 SQLSTATE / MySQL Error 并输出“拦截成功”验证报告，
--           可直接一次性跑通，也可在课堂汇报时单独复制任意一条裸语句现场展示报错回滚）
--   Part D. 双会话“并发抢最后一件（飞天白酒 1 瓶）”行锁与防超卖实操演示脚本
-- ============================================================================

SET NAMES utf8mb4;
USE sams_ops;

-- ============================================================================
-- Part A. 信息查询（对照第 1 章 F01–F32 与管理层经营汇总需求）
-- ============================================================================

-- [Q01] 核心演示链 · 问题批次【正向质量追溯】（1.1节 / 图2-4）：
--       假设冷藏鲜牛奶批次 B20261201_MILK_A 抽检发现口感异常，一键正向定位：
--       ① 门店与各云仓当前剩余在库量；② 全部受影响的历史销售订单、售出渠道、购买数量及持卡人联系方式！
SELECT
    batch_no                  AS 问题批次号,
    product_name              AS 商品名称,
    sold_from_location_name   AS 售出地点,
    sold_channel_type         AS 渠道类型,
    current_location_on_hand  AS 该地点当前剩余在库量,
    order_no                  AS 受影响订单号,
    sold_qty                  AS 售出该批次数量,
    ordered_at                AS 购买时间,
    customer_type             AS 顾客类型,
    card_no                   AS 会员卡号,
    contact_name              AS 联系人姓名,
    contact_phone             AS 联系电话,
    COALESCE(address_snapshot, '门店现场自提') AS 配送地址或自提
FROM v_batch_trace_forward
WHERE batch_no = 'B20261201_MILK_A'
ORDER BY ordered_at;

-- [Q02] 核心演示链 · 问题批次【反向供应链追溯】（1.1节 / 图2-6）：
--       对同一问题批次 B20261201_MILK_A 反向追查：生产厂商许可证、各次到货验收单、随货来货批号、
--       现场实测存储条件、收货验收员及上游签约供应商！
SELECT
    batch_no                   AS 问题批次号,
    product_name               AS 商品名称,
    production_date            AS 生产日期,
    expiry_date                AS 到期日,
    manufacturer_name          AS 生产厂商,
    production_license_no      AS 生产许可证号,
    receipt_no                 AS 验收单号,
    received_location_id       AS 验收地点,
    supplier_lot_no            AS 随货单来货批号,
    received_qty               AS 该次入库数量,
    measured_storage_condition AS 现场实测温层,
    inspector_name             AS 收货验收员,
    po_no                      AS 关联采购单号,
    supplier_name              AS 签约供应商
FROM v_batch_trace_backward
WHERE batch_no = 'B20261201_MILK_A'
ORDER BY inspected_at;

-- [Q03] 多批次凑单（FEFO）穿透核验查询（多表 INNER JOIN）：
--       展示同一条订单明细（如线上亲友卡订单 SO202612050002 行1 购买5件鲜牛奶、门店订单 SO202612050001 行1 购买3件）
--       如何由两个不同商品批次共同凑齐，且分摊数量之和严格等于订单明细数量（C02）
SELECT
    so.order_no                AS 订单号,
    vlt.location_name          AS 履约地点,
    soi.line_no                AS 行号,
    ps.product_name            AS 商品名称,
    soi.quantity               AS 订单行购买总数,
    bi.batch_no                AS 实际出货批次号,
    pb.expiry_date             AS 批次到期日,
    sba.sold_qty               AS 本批次分摊数量,
    vsbs.registration_source   AS 批次登记来源
FROM sales_order AS so
JOIN sales_order_item AS soi
  ON soi.order_no = so.order_no
JOIN sales_batch_allocation AS sba
  ON sba.order_no = soi.order_no AND sba.line_no = soi.line_no
JOIN v_sales_batch_source AS vsbs
  ON vsbs.allocation_id = sba.allocation_id
JOIN batch_inventory AS bi
  ON bi.stock_item_id = sba.stock_item_id
JOIN product_batch AS pb
  ON pb.batch_no = bi.batch_no
JOIN product_sku AS ps
  ON ps.sku_id = soi.sku_id
JOIN v_location_type AS vlt
  ON vlt.location_id = so.fulfill_location_id
WHERE (so.order_no, soi.line_no) IN (
    SELECT order_no, line_no
    FROM sales_batch_allocation
    GROUP BY order_no, line_no
    HAVING COUNT(*) >= 2
)
ORDER BY so.order_no, pb.expiry_date;

-- [Q04] 门店与两座云仓实时库存全景（在库量 vs 有效预占量 vs 可售余额 + 临期天数计算）：
SELECT
    location_id                             AS 地点编号,
    location_name                           AS 地点名称,
    sku_id                                  AS SKU,
    product_name                            AS 商品名称,
    batch_no                                AS 批次号,
    sku_storage_condition                   AS 温层,
    expiry_date                             AS 到期日,
    DATEDIFF(expiry_date, '2026-12-08')     AS 剩余保质天数,
    on_hand_qty                             AS 实物在库量,
    reserved_qty                            AS 有效预占量,
    available_qty                           AS 实时可售余额,
    batch_status                            AS 批次状态
FROM v_batch_inventory_available
ORDER BY location_id, sku_id, expiry_date;

-- [Q05] 补货预警与未完结采购在途对比（LEFT JOIN 外连接补零，Lecture 3 外连接考点）：
SELECT
    c.location_id                           AS 地点编号,
    c.location_name                         AS 地点名称,
    c.sku_id                                AS SKU,
    c.product_name                          AS 商品名称,
    c.saleable_available_qty                AS 当前可售量,
    c.reorder_threshold                     AS 补货阈值,
    c.shortage_qty                          AS 缺口数量,
    COALESCE(intransit.pending_po_qty, 0)   AS 在途未收采购量
FROM v_replenishment_candidates AS c
LEFT JOIN (
    SELECT
        target_location_id,
        sku_id,
        SUM(pending_qty) AS pending_po_qty
    FROM v_po_item_received
    WHERE po_status IN ('已下单', '部分收货')
    GROUP BY target_location_id, sku_id
) AS intransit
  ON intransit.target_location_id = c.location_id
 AND intransit.sku_id = c.sku_id
ORDER BY c.shortage_qty DESC, c.location_id;

-- [Q06] 采购单分批到货验收与拒收明细核对（展示 PO2026120101 分2次验收 + 10件温控异常拒收不计入已收量）：
SELECT
    po_no         AS 采购单号,
    line_no       AS 行号,
    sku_id        AS SKU,
    product_name  AS 商品名称,
    order_qty     AS 采购数量,
    received_qty  AS 合格已收数量,
    rejected_qty  AS 累计拒收数量,
    pending_qty   AS 剩余待收数量,
    po_status     AS 采购单状态
FROM v_po_item_received
WHERE po_no = 'PO2026120101'
ORDER BY line_no;

-- [Q07] 公共表表达式（CTE）与窗口函数（RANK / SUM OVER，Lecture 4 高阶查询考点）：
--       按会员账户（合并主卡与名下亲友卡消费！）统计有效消费订单数、净消费总额、会籍内消费排名及营收占比！
WITH member_spend_cte AS (
    SELECT
        m.member_id,
        m.member_name,
        m.membership_status,
        COUNT(DISTINCT vos.order_no)         AS valid_order_cnt,
        COUNT(DISTINCT vos.card_no)          AS cards_used_cnt,
        COALESCE(SUM(vos.paid_amount), 0.00) AS total_paid,
        COALESCE(SUM(vos.refunded_amount), 0.00) AS total_refunded,
        COALESCE(SUM(vos.net_received_amount), 0.00) AS net_spend
    FROM member AS m
    LEFT JOIN member_card AS mc
      ON mc.member_id = m.member_id
    LEFT JOIN v_order_summary AS vos
      ON vos.card_no = mc.card_no
     AND vos.order_status NOT IN ('待支付', '已取消')
    GROUP BY m.member_id, m.member_name, m.membership_status
)
SELECT
    member_id                                                         AS 会员号,
    member_name                                                       AS 主卡姓名,
    membership_status                                                 AS 会籍状态,
    valid_order_cnt                                                   AS 成交订单数,
    cards_used_cnt                                                    AS 实际动销卡数,
    total_paid                                                        AS 累计实付额,
    total_refunded                                                    AS 累计退款额,
    net_spend                                                         AS 净消费贡献,
    RANK() OVER (ORDER BY net_spend DESC)                             AS 消费贡献排名,
    ROUND(net_spend * 100.0 / NULLIF(SUM(net_spend) OVER (), 0), 2)   AS 占会员总净营收百分比
FROM member_spend_cte
ORDER BY 消费贡献排名, member_id;

-- [Q08] 相关子查询 EXISTS / NOT EXISTS（Lecture 4 子查询考点）：
--       查询在区域 Z002（钱江新城双仓覆盖区）能够【单仓整单承接】“1盒冷冻哈根达斯 SKU00006 + 1盒常温坚果 SKU00009”的云仓
--       （预期仅返回 WH001，因为 WH002 不满足冷冻存储条件！）
SELECT
    cw.location_id        AS 候选云仓编号,
    il.location_name      AS 云仓名称,
    il.storage_condition  AS 具备温层能力,
    cw.fulfillment_window AS 履约时段
FROM cloud_warehouse AS cw
JOIN inventory_location AS il
  ON il.location_id = cw.location_id
WHERE EXISTS (
    SELECT 1 FROM warehouse_coverage AS wc
    WHERE wc.warehouse_id = cw.location_id
      AND wc.zone_id = 'Z002'
)
AND NOT EXISTS (
    -- 不存在任何一个待购 SKU 在该云仓温层不兼容或可售量不足
    SELECT 1
    FROM (
        SELECT 'SKU00006' AS req_sku, 1 AS req_qty
        UNION ALL
        SELECT 'SKU00009' AS req_sku, 1 AS req_qty
    ) AS cart
    JOIN product_sku AS ps ON ps.sku_id = cart.req_sku
    WHERE fn_storage_compatible(il.storage_condition, ps.storage_condition) = 0
       OR fn_get_warehouse_sku_available(cw.location_id, cart.req_sku, '2026-12-08') < cart.req_qty
);

-- [Q09] 运营经理经营汇总：线上云仓 vs 线下门店、会员 vs 非会员渠道营收对比（F32）：
SELECT
    order_channel            AS 销售渠道,
    customer_type            AS 顾客类型,
    SUM(order_count)         AS 有效订单笔数,
    SUM(gross_merchandise_value) AS 商品成交总额,
    SUM(total_shipping_fee)  AS 运费收入,
    SUM(total_paid_amount)   AS 累计实收总额,
    SUM(total_refunded_amount) AS 累计退款总额,
    SUM(total_net_revenue)   AS 净营收金额
FROM v_mgr_channel_sales_daily
GROUP BY order_channel, customer_type
ORDER BY 净营收金额 DESC;

-- [Q10] 商品 SKU 动销与退货率排行（CASE 搜索分档评级，对照《实操开卷参考》第 25 页）：
SELECT
    sku_id               AS SKU,
    product_name         AS 商品名称,
    category             AS 品类,
    total_sold_qty       AS 累计售出件数,
    total_sales_amount   AS 累计销售额,
    total_returned_qty   AS 已结算退货件数,
    total_returned_amount AS 累计退款额,
    COALESCE(qty_return_rate_pct, 0.00) AS 数量退货率百分比,
    CASE
        WHEN total_sold_qty = 0 THEN '未动销'
        WHEN COALESCE(qty_return_rate_pct, 0) >= 20 THEN '高退货重点复盘'
        WHEN COALESCE(qty_return_rate_pct, 0) > 0  THEN '存在少量退货'
        ELSE '零退货优质品'
    END                  AS 质量售后评级
FROM v_mgr_sku_return_rate
ORDER BY total_sales_amount DESC;

-- [Q11] 全库库存流水四路溯源全景穿透对账单（UNION / COALESCE 还原每笔流水的唯一业务源单号）：
SELECT
    sl.ledger_id           AS 流水号,
    bi.location_id         AS 地点,
    bi.batch_no            AS 批次号,
    sl.change_type         AS 变动类型,
    sl.change_qty          AS 变动数量,
    sl.occurred_at         AS 发生时间,
    CASE
        WHEN s_sale.ledger_id IS NOT NULL THEN CONCAT('销售订单:', s_sale.order_no)
        WHEN s_rec.ledger_id  IS NOT NULL THEN CONCAT('验收单:', s_rec.receipt_no, '#行', s_rec.line_no)
        WHEN s_ret.ledger_id  IS NOT NULL THEN CONCAT('退货行ID:', s_ret.return_item_id)
        WHEN s_adj.ledger_id  IS NOT NULL THEN CONCAT('调整单:', s_adj.adjustment_no)
    END                    AS 唯一业务溯源凭证
FROM stock_ledger AS sl
JOIN batch_inventory AS bi        ON bi.stock_item_id = sl.stock_item_id
LEFT JOIN ledger_src_sale       AS s_sale ON s_sale.ledger_id = sl.ledger_id
LEFT JOIN ledger_src_receipt    AS s_rec  ON s_rec.ledger_id  = sl.ledger_id
LEFT JOIN ledger_src_return     AS s_ret  ON s_ret.ledger_id  = sl.ledger_id
LEFT JOIN ledger_src_adjustment AS s_adj  ON s_adj.ledger_id  = sl.ledger_id
ORDER BY sl.ledger_id;

-- [Q12] 全库数据一致性零误差双项审计（预期两项异常记录数均为 0！）：
SELECT
    (SELECT COUNT(*) FROM v_audit_ledger_source) AS 流水来源非恰一次异常数,
    (SELECT COUNT(*) FROM v_audit_on_hand)       AS 在库量与流水不平异常数;


-- ============================================================================
-- Part B. 数据更改（INSERT / UPDATE / DELETE）规范业务演示（Lecture 3 & 4 DML）
-- ============================================================================

-- [DML-1] UPDATE 演示：“存快照、算派生”核心验证（3.3 / 3.4节）
--         将 SKU00001 娟姗鲜牛奶当前会员价从 39.90 调高至 42.90（非会员价调至 48.90），
--         验证历史订单 SO202612040001 明细中的成交单价快照仍稳固保持 39.90 元不变！
UPDATE product_sku
SET member_price     = 42.90,
    non_member_price = 48.90
WHERE sku_id = 'SKU00001';

SELECT
    ps.sku_id,
    ps.member_price     AS 调价后当前会员价,
    soi.order_no        AS 历史订单号,
    soi.deal_price      AS 历史订单成交单价快照
FROM product_sku AS ps
JOIN sales_order_item AS soi ON soi.sku_id = ps.sku_id
WHERE ps.sku_id = 'SKU00001' AND soi.order_no = 'SO202612040001';

-- 恢复原价以免影响后续测试基准
UPDATE product_sku
SET member_price     = 39.90,
    non_member_price = 45.90
WHERE sku_id = 'SKU00001';

-- [DML-2] UPDATE 演示：问题批次质量冻结应急处置
--         将门店剩余的 B20261201_MILK_A 批次状态改为“质量冻结”，立刻看到门店鲜牛奶可售量自动剔除该批次！
SELECT fn_get_warehouse_sku_available('ST001', 'SKU00001', '2026-12-08') AS 冻结前门店鲜牛奶可售量;

UPDATE batch_inventory
SET batch_status = '质量冻结'
WHERE location_id = 'ST001' AND batch_no = 'B20261201_MILK_A';

SELECT fn_get_warehouse_sku_available('ST001', 'SKU00001', '2026-12-08') AS 冻结后门店鲜牛奶可售量_仅剩新批次B;

-- 演示完毕恢复为“正常可售”
UPDATE batch_inventory
SET batch_status = '正常可售'
WHERE location_id = 'ST001' AND batch_no = 'B20261201_MILK_A';

-- [DML-3] INSERT + DELETE 演示：新增一条临时草稿供应商资质，随后对未产生外键依赖的草稿记录执行合规 DELETE
INSERT INTO supplier_qualification (qualification_id, supplier_id, certificate_type, valid_until, review_result)
VALUES ('QUAL_TEMP_99', 'SUP004', '有机产品认证草稿', '2028-12-31', '待审核');

DELETE FROM supplier_qualification
WHERE qualification_id = 'QUAL_TEMP_99' AND review_result = '待审核';


-- ============================================================================
-- Part C. 12 组反向边界与异常拦截自动化验证套件（Constraint & Trigger Negative Tests）
-- 说明：为方便一键执行整套脚本并产出清晰的《异常拦截测试结果汇总表》，
--       此处用临时辅助过程 sp_run_negative_tests 逐条触发违规操作、捕获 SQLSTATE 与报错文本并自动验证回滚！
-- ============================================================================

DROP TEMPORARY TABLE IF EXISTS tmp_negative_test_results;
CREATE TEMPORARY TABLE tmp_negative_test_results (
    test_id       VARCHAR(10)  NOT NULL PRIMARY KEY,
    constraint_lv VARCHAR(30)  NOT NULL,
    test_scenario VARCHAR(100) NOT NULL,
    outcome       VARCHAR(20)  NOT NULL,
    mysql_errno   INT          NULL,
    sql_state     CHAR(5)      NULL,
    error_message VARCHAR(255) NULL
);

DROP PROCEDURE IF EXISTS sp_run_negative_tests;

DELIMITER $$
CREATE PROCEDURE sp_run_negative_tests()
BEGIN
    DECLARE v_err_no  INT DEFAULT 0;
    DECLARE v_state   CHAR(5) DEFAULT '00000';
    DECLARE v_msg     VARCHAR(255) DEFAULT '';
    DECLARE v_caught  TINYINT(1) DEFAULT 0;
    DECLARE v_wh_out  VARCHAR(16);
    DECLARE v_alloc   BIGINT;
    DECLARE v_any_led BIGINT;

    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1
            v_err_no = MYSQL_ERRNO,
            v_state  = RETURNED_SQLSTATE,
            v_msg    = MESSAGE_TEXT;
        SET v_caught = 1;
    END;

    -- [T01] 第一层 FK 外键参照完整性：删除已被员工/库存引用的门店 ST001（ON DELETE RESTRICT 拒绝）
    SET v_caught = 0;
    DELETE FROM store WHERE location_id = 'ST001';
    INSERT INTO tmp_negative_test_results VALUES (
        'T01', '第1层:FK参照', '删除仍有关联缴费/库存子记录的门店 ST001',
        IF(v_caught = 1, '拦截成功', '未拦截异常!'), v_err_no, v_state, LEFT(v_msg, 250)
    );

    -- [T02] 第二层 CHECK 约束（C08）：销售订单同时填写会员卡号与非会员购买人编号（违反身份 XOR 互斥）
    SET v_caught = 0;
    INSERT INTO sales_order (
        order_no, card_no, buyer_id, fulfill_location_id, zone_id,
        cashier_id, ordered_at, shipping_fee, address_snapshot, order_status
    ) VALUES (
        'SO_BAD_XOR', 'SC800001', 'G00001', 'WH001', 'Z001',
        NULL, '2026-12-08 12:00:00', 0.00, '测试地址', '待支付'
    );
    INSERT INTO tmp_negative_test_results VALUES (
        'T02', '第2层:CHECK(C08)', '订单同时填入card_no与buyer_id违反身份XOR互斥',
        IF(v_caught = 1, '拦截成功', '未拦截异常!'), v_err_no, v_state, LEFT(v_msg, 250)
    );

    -- [T03] 第二层 CHECK 约束（chk_ri_qty）：退货明细核准数量 approved_qty(2) 大于申请数量 requested_qty(1)
    --       注：RO202612070002 原批次售出 2 件、申请退 1 件，核准改 2 件不超原售量但违反表内 CHECK (approved_qty <= requested_qty)
    SET v_caught = 0;
    UPDATE return_item
    SET approved_qty = 2
    WHERE return_no = 'RO202612070002' AND return_line_no = 1;
    INSERT INTO tmp_negative_test_results VALUES (
        'T03', '第2层:CHECK', '退货明细核准数量(2)超过申请数量(1)',
        IF(v_caught = 1, '拦截成功', '未拦截异常!'), v_err_no, v_state, LEFT(v_msg, 250)
    );

    -- [T04] 第三层 触发器 + 函数（R01）：使用已过期会籍卡 SC800008（钱伟民）在门店收银结账
    SET v_caught = 0;
    CALL sp_store_checkout(
        'SO_BAD_EXPIRED', 'ST001', 'SC800008', 'EMP003',
        'PAY_BAD_01', '微信支付',
        JSON_ARRAY(JSON_OBJECT('line_no', 1, 'sku_id', 'SKU00008', 'qty', 1,
            'batches', JSON_ARRAY(JSON_OBJECT('batch_no', 'B20261010_RICE_01', 'sold_qty', 1)))),
        '2026-12-08 12:10:00'
    );
    INSERT INTO tmp_negative_test_results VALUES (
        'T04', '第3层:验卡(R01)', '持已过期会籍会员卡 SC800008 在门店结账',
        IF(v_caught = 1, '拦截成功', '未拦截异常!'), v_err_no, v_state, LEFT(v_msg, 250)
    );

    -- [T05] 第三层 存储过程选仓校验（F09/R05）：收货地址落在无云仓覆盖的远郊区域 Z004（地址超区）
    SET v_caught = 0;
    CALL sp_online_place_order(
        'SO_BAD_ZONE', 'SC800001', NULL, 'Z004', '杭州市临安区青山湖科技城测试地址',
        JSON_ARRAY(JSON_OBJECT('line_no', 1, 'sku_id', 'SKU00008', 'qty', 1)),
        '2026-12-08 12:15:00', v_wh_out
    );
    INSERT INTO tmp_negative_test_results VALUES (
        'T05', '第3层:选仓(F09)', '向无任何云仓覆盖的区域 Z004 提交线上订单',
        IF(v_caught = 1, '拦截成功', '未拦截异常!'), v_err_no, v_state, LEFT(v_msg, 250)
    );

    -- [T06] 第三层 温层匹配校验（F10/R05）：在仅由 WH002（常温/冷藏，无冷冻）覆盖的滨江 Z003 购买冷冻黑虎虾仁 SKU00005
    SET v_caught = 0;
    CALL sp_online_place_order(
        'SO_BAD_FREEZE', 'SC800001', NULL, 'Z003', '杭州市滨江区奥体中心测试地址',
        JSON_ARRAY(JSON_OBJECT('line_no', 1, 'sku_id', 'SKU00005', 'qty', 1)),
        '2026-12-08 12:20:00', v_wh_out
    );
    INSERT INTO tmp_negative_test_results VALUES (
        'T06', '第3层:温层(R05)', '在仅无冷冻云仓WH002覆盖的Z003购买冷冻虾仁',
        IF(v_caught = 1, '拦截成功', '未拦截异常!'), v_err_no, v_state, LEFT(v_msg, 250)
    );

    -- [T07] 第三层 渠道与会员专享校验（R04）：非会员购买人 G00002 尝试线上下单“仅会员可购”的瑞士卷 SKU00002
    SET v_caught = 0;
    CALL sp_online_place_order(
        'SO_BAD_MEMONLY', NULL, 'G00002', 'Z001', '杭州市西湖区紫金港测试地址',
        JSON_ARRAY(JSON_OBJECT('line_no', 1, 'sku_id', 'SKU00002', 'qty', 1)),
        '2026-12-08 12:25:00', v_wh_out
    );
    INSERT INTO tmp_negative_test_results VALUES (
        'T07', '第3层:会员专享(R04)', '非会员 G00002 尝试购买“仅会员可购”瑞士卷',
        IF(v_caught = 1, '拦截成功', '未拦截异常!'), v_err_no, v_state, LEFT(v_msg, 250)
    );

    -- [T08] 第三层 订单状态机保护（R07）：尝试对“已出库”配送中的订单 SO202612060002 执行出库前取消
    SET v_caught = 0;
    CALL sp_online_cancel_order('SO202612060002', '2026-12-08 12:30:00');
    INSERT INTO tmp_negative_test_results VALUES (
        'T08', '第3层:状态机(R07)', '尝试取消已拣货出库在途的线上订单 SO202612060002',
        IF(v_caught = 1, '拦截成功', '未拦截异常!'), v_err_no, v_state, LEFT(v_msg, 250)
    );

    -- [T09] 第三层 累计退货防超量（C03/R10）：SO202612040001 鲜牛奶原买2件、已退1件，现尝试再退 2 件（累计3>2）
    SELECT sba.allocation_id INTO v_alloc
    FROM sales_batch_allocation AS sba
    WHERE sba.order_no = 'SO202612040001' AND sba.line_no = 1;
    SET v_caught = 0;
    CALL sp_apply_return(
        'RO_BAD_OVERQTY', 'SO202612040001', 'ST001', '测试超量退货',
        JSON_ARRAY(JSON_OBJECT('return_line_no', 1, 'allocation_id', v_alloc, 'requested_qty', 2)),
        '2026-12-08 12:35:00'
    );
    INSERT INTO tmp_negative_test_results VALUES (
        'T09', '第3层:防超退(C03)', '原售2件已退1件后再次申请退2件(累计超原售量)',
        IF(v_caught = 1, '拦截成功', '未拦截异常!'), v_err_no, v_state, LEFT(v_msg, 250)
    );

    -- [T10] 第三层 退货时限校验（R10）：对 2026-10-20 成交的历史订单 SO202610200001 在 12-08 申请退货（已达49天>30天）
    SELECT allocation_id INTO v_alloc
    FROM sales_batch_allocation WHERE order_no = 'SO202610200001' LIMIT 1;
    SET v_caught = 0;
    CALL sp_apply_return(
        'RO_BAD_EXPIRED', 'SO202610200001', 'ST001', '超过30天退货测试',
        JSON_ARRAY(JSON_OBJECT('return_line_no', 1, 'allocation_id', v_alloc, 'requested_qty', 1)),
        '2026-12-08 12:40:00'
    );
    INSERT INTO tmp_negative_test_results VALUES (
        'T10', '第3层:退货时限(R10)', '对成交已满49天的订单申请退货(超出30天时限)',
        IF(v_caught = 1, '拦截成功', '未拦截异常!'), v_err_no, v_state, LEFT(v_msg, 250)
    );

    -- [T11] 第三层 供货协议区间防重叠触发器：插入与 SUP001+SKU00001 既有协议(2026-01-01~2027-12-31)交叉的新协议
    SET v_caught = 0;
    INSERT INTO supply_agreement (supplier_id, sku_id, effective_date, termination_date)
    VALUES ('SUP001', 'SKU00001', '2026-06-01', '2028-06-01');
    INSERT INTO tmp_negative_test_results VALUES (
        'T11', '第3层:区间防重叠', '插入与既有生效期重叠的同供应商同SKU供货协议',
        IF(v_caught = 1, '拦截成功', '未拦截异常!'), v_err_no, v_state, LEFT(v_msg, 250)
    );

    -- [T12] 第三层 审计防删触发器 + 流水四选一互斥：尝试物理删除已入账的库存流水记录
    SELECT MIN(ledger_id) INTO v_any_led FROM stock_ledger;
    SET v_caught = 0;
    DELETE FROM stock_ledger WHERE ledger_id = v_any_led;
    INSERT INTO tmp_negative_test_results VALUES (
        'T12', '第3层:防物理删除', '尝试 DELETE 已入账的历史库存流水记录',
        IF(v_caught = 1, '拦截成功', '未拦截异常!'), v_err_no, v_state, LEFT(v_msg, 250)
    );
END$$
DELIMITER ;

-- 执行全部 12 组反向异常测试并打印汇总结果表
CALL sp_run_negative_tests();
SELECT
    test_id       AS 用例编号,
    constraint_lv AS 约束层级,
    test_scenario AS 违规测试场景,
    outcome       AS 验证结论,
    mysql_errno   AS 错误码,
    sql_state     AS 状态码,
    error_message AS 数据库拦截报错信息
FROM tmp_negative_test_results
ORDER BY test_id;

DROP PROCEDURE IF EXISTS sp_run_negative_tests;


-- ============================================================================
-- Part D. 并发抢最后一件（飞天白酒 SKU00011 在 WH001 仅存 1 瓶）验证与双终端演示指南
-- ============================================================================

-- D.1 单会话连续抢购验证：会员 A 抢先预占最后 1 瓶成功 -> 会员 B 紧接着抢购同款因可售余额归零被拦截 -> 会员 A 取消订单释放库存！
CALL sp_online_place_order(
    'SO20261208_RACE_A', 'SC800001', NULL, 'Z001',
    '杭州市西湖区紫金文苑12幢1502室（并发抢购会话A）',
    JSON_ARRAY(JSON_OBJECT('line_no', 1, 'sku_id', 'SKU00011', 'qty', 1)),
    '2026-12-08 20:00:00',
    @race_wh_a
);

-- 查看此时飞天白酒库存：实物在库量仍为 1，但有效预占量为 1，实时可售余额 = 0！
SELECT location_id, sku_id, product_name, on_hand_qty, reserved_qty, available_qty
FROM v_batch_inventory_available
WHERE location_id = 'WH001' AND sku_id = 'SKU00011';

-- 此时若有第二个请求抢购，将直接被拦截（课堂双终端并发锁等待演示步骤见下方注释）；
-- 测试完毕后将会员 A 的测试抢购单取消，释放预占（reservation_status -> '已释放'）使可售余额恢复为 1：
CALL sp_online_cancel_order('SO20261208_RACE_A', '2026-12-08 20:05:00');
-- 注：已取消订单及其“已释放”预占轨迹完整保留在库中，体现“取消只释放预占、不物理删单”的真实闭环！

SELECT location_id, sku_id, product_name, on_hand_qty, reserved_qty, available_qty
FROM v_batch_inventory_available
WHERE location_id = 'WH001' AND sku_id = 'SKU00011';

/*
-------------------------------------------------------------------------------
【课堂 15 分钟汇报 · 双终端真实并发排他锁（SELECT ... FOR UPDATE）现场演示脚本】
开启两个 MySQL 终端窗口（Session 1 与 Session 2），按时间顺序粘贴：

-- [Session 1] 手动开启事务并锁定 WH001 飞天白酒最后1瓶库存项（模拟 sp_online_place_order 内部加锁瞬间）：
USE sams_ops;
START TRANSACTION;
SELECT stock_item_id, on_hand_qty
FROM batch_inventory
WHERE location_id = 'WH001' AND batch_no = 'B20260901_WINE_01'
FOR UPDATE;
-- （此时不要 COMMIT，切到 Session 2）

-- [Session 2] 同时调用线上下单存储过程抢购最后 1 瓶飞天白酒：
USE sams_ops;
CALL sp_online_place_order(
    'SO20261208_CONC_2', 'SC800003', NULL, 'Z001', '杭州市西湖区并发测试地址B',
    '[{"line_no":1,"sku_id":"SKU00011","qty":1}]', NOW(), @wh2
);
-- 现象：Session 2 在执行到批次库存 FOR UPDATE 时立刻阻塞挂起（等待 Session 1 释放 X 排他锁）！

-- [Session 1] 写入预占并提交事务：
-- 假设在 Session 1 完成下单提交 COMMIT 后，Session 2 拿到锁继续执行，二次复核发现可售余额已为 0，
-- 立即触发 SIGNAL SQLSTATE '45000' 回滚并报错：“并发预占失败（C01）：加锁复核后云仓可售库存已被其他并发订单抢占”！
COMMIT;
-------------------------------------------------------------------------------
*/

-- ============================================================================
-- 05_queries_and_dml.sql 结束
-- ============================================================================
