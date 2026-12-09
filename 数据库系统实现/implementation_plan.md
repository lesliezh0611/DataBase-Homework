# 第 4 章 数据库系统实现 · 实施方案（待确认）

> **项目依据**　[第 1 章 需求分析（整合版）](../需求分析/第1章-需求分析（整合版）.md)（F01–F32、R01–R14、C01–C08、第 1.6.3 节数据量）、[修订版 ER 图集](../概念结构设计/修订版/商超运营数据库-ER图集-修订版.pdf)（32 个实体）、[第 3 章 逻辑结构设计](../逻辑结构设计/第3章-逻辑结构设计.md)、[数据库模式图](../逻辑结构设计/数据库模式图.svg)（40 张表及其 PK/AK/FK）和[第一次大作业要求](../第一次大作业A%281%29.docx)。
>
> **课程资料**　[Lecture 3](../../Lecture%203%20-%20SQL数据操纵I%286%29.pdf)、[Lecture 4](../../Lecture%204%20-%20SQL数据操纵II%284%29.pdf)、[Lecture 5](../../Lecture%205%20-%20SQL数据定义%287%29.pdf)、[Lecture 6](../../Lecture%206%20-%20SQL授权和编程%281%29.pdf)、[Lecture 7 第 18–21 页](../Lecture%207%20-%20数据库设计与ER模型%287%29.pdf#page=18)和 [Lecture 9](../../Lecture%209%20-%20索引和触发器%281%29.pdf)。原方案还引用 Lecture 10 和《数据库实操开卷参考》，本地工作区缺少对应文件。

---

## 1. 总体约定

| 项目 | 约定 |
|---|---|
| 数据库 | `sams_ops`，`DEFAULT CHARSET utf8mb4 COLLATE utf8mb4_0900_ai_ci`，InnoDB |
| “架构” | MySQL 中 `SCHEMA ≡ DATABASE`（实操参考第 1 页），故用一个库承载全部对象；6 个业务主题在数据字典与脚本分节中体现（不拆多库，避免跨库外键与授权复杂化） |
| 命名 | 表/列 `snake_case`；约束 `pk_`/`uq_`/`fk_<子表>_<父表>`/`chk_<表>_<含义>`；索引 `idx_`；视图 `v_`；函数 `fn_`；过程 `sp_`；触发器 `trg_<表>_<bi/bu/bd/ai>`；角色 `r_`；每列附中文 `COMMENT` |
| 键类型 | 业务编码用带前缀的定长/变长字符（如 `ST001` 门店、`WH001` 云仓、`SKU00001`）；4 个单列 AK 与流水号用 `AUTO_INCREMENT`（AK 上建 `UNIQUE`，满足自增列须被索引） |
| 金额/数量 | 金额 `DECIMAL(10,2)`；数量 `INT` + `CHECK > 0`；流水变动量带符号（入库正、出库负） |
| 外键动作 | 全部 `ON DELETE RESTRICT ON UPDATE RESTRICT`（历史单据保留完整引用链） |
| 验证 | 本机已装 **MySQL 8.4.11**（8.0 语法兼容）。我已在 `/tmp` 初始化了一个**临时测试实例**，但沙箱禁止连接其 socket——**需要您批准以“绕过沙箱”方式运行测试命令**，否则退回 Python 静态校验 |

---

## 2. 40 张表中英文映射（含列）

### 地点与会籍（8）
| # | 中文表 | 英文表 | 列（PK 加粗，AK 标 ᴬᴷ，FK 标 →） |
|---|---|---|---|
| 1 | 库存地点 | `inventory_location` | **location_id**, location_name, address, storage_condition |
| 2 | 门店 | `store` | **location_id**→1, business_hours, stock_capacity |
| 3 | 云仓 | `cloud_warehouse` | **location_id**→1, fulfillment_window, storage_capacity |
| 4 | 员工 | `employee` | **employee_id**, employee_name, position, location_id→1 |
| 5 | 会员 | `member` | **member_id**, member_name, phone, register_channel, membership_status |
| 6 | 会员卡 | `member_card` | **card_no**, member_id→5, card_type, holder_name, relation_to_primary, holder_phone, card_status, activation_status |
| 7 | 缴费记录 | `membership_payment` | **payment_no**, card_no→6, store_id→2, handler_id→4, payment_type, amount, paid_at |
| 8 | 会籍周期 | `membership_period` | **member_id**→5, **period_start**, period_end, membership_type, payment_noᴬᴷ→7 |

### 商品与供货（7）
| 9 | 商品 SKU | `product_sku` | **sku_id**, product_name, category, specification, storage_condition, shelf_life_days, member_price, non_member_price, online_saleable, member_only, reorder_threshold |
|---|---|---|---|
| 10 | 生产厂商 | `manufacturer` | **manufacturer_id**, manufacturer_name, production_license_no, origin |
| 11 | 商品批次 | `product_batch` | **batch_no**, sku_id→9, manufacturer_id→10, production_date, expiry_date |
| 12 | 供应商 | `supplier` | **supplier_id**, supplier_name, credit_codeᴬᴷ（统一社会信用代码）, admission_status, settlement_method |
| 13 | 供应商供货品类 | `supplier_category` | **supplier_id**→12, **category** |
| 14 | 资质 | `supplier_qualification` | **qualification_id**, supplier_id→12, certificate_type, valid_until, review_result |
| 15 | 供货协议 | `supply_agreement` | **supplier_id**→12, **sku_id**→9, **effective_date**, termination_date |

### 采购与验收（5）
| 16 | 采购单 | `purchase_order` | **po_no**, supplier_id→12, target_location_id→1, purchaser_id→4, ordered_at, po_status |
|---|---|---|---|
| 17 | 采购明细 | `purchase_order_item` | **po_no**→16, **line_no**, po_item_idᴬᴷ, sku_id→9, order_qty |
| 18 | 验收单 | `goods_receipt` | **receipt_no**, po_no→16, received_location_id→1, inspector_id→4, inspected_at, inspection_result |
| 19 | 实收明细 | `goods_receipt_item` | **receipt_no**→18, **line_no**, po_item_id→17(AK), supplier_lot_no, received_qty, measured_storage_condition, line_result, created_batch_no?→11 |
| 20 | 补货提醒 | `replenishment_alert` | **alert_id**, location_id→1, sku_id→9, available_snapshot, threshold_snapshot, generated_at, alert_status, po_no?→16 |

### 销售与履约（9）
| 21 | 非会员购买人 | `guest_buyer` | **buyer_id**, buyer_name, phone |
|---|---|---|---|
| 22 | 配送区域 | `delivery_zone` | **zone_id**, city, zone_description |
| 23 | 云仓覆盖 | `warehouse_coverage` | **warehouse_id**→3, **zone_id**→22 |
| 24 | 销售订单 | `sales_order` | **order_no**, card_no?→6, buyer_id?→21, fulfill_location_id→1, zone_id?→22, cashier_id?→4, ordered_at, shipping_fee, address_snapshot, order_status |
| 25 | 订单明细 | `sales_order_item` | **order_no**→24, **line_no**, sku_id→9, quantity, deal_price |
| 26 | 支付记录 | `payment_record` | **payment_txn_no**, order_no→24, payment_method, amount, paid_at, payment_status |
| 27 | 配送单 | `delivery_order` | **delivery_no**, order_noᴬᴷ→24, carrier, courier_name, delivery_status, delivered_at |
| 28 | 库存预占 | `stock_reservation` | **(order_no, line_no)**→25, **stock_item_id**→34(AK), reserved_qty, reservation_status, reserved_at |
| 29 | 实际销售批次 | `sales_batch_allocation` | **(order_no, line_no)**→25, **stock_item_id**→34(AK), allocation_idᴬᴷ, sold_qty |

### 退货与退款（4）
| 30 | 退货单 | `return_order` | **return_no**, order_no→24, receive_location_id?→1, inspector_id?→4, applied_at, reason, review_result, reject_reason, signed_at, return_status |
|---|---|---|---|
| 31 | 退货明细 | `return_item` | **return_no**→30, **return_line_no**, return_item_idᴬᴷ, allocation_id→29(AK), requested_qty, approved_qty, qc_result, disposal_method, disposed_at |
| 32 | 退款记录 | `refund_record` | **refund_no**, return_no→30, payment_txn_no→26, refund_operator_id→4, amount, refunded_at, refund_status |
| 33 | 退款分摊 | `refund_allocation` | **refund_no**→32, **return_item_id**→31(AK), allocated_amount |

### 库存与溯源（7）
| 34 | 批次库存 | `batch_inventory` | **location_id**→1, **batch_no**→11, stock_item_idᴬᴷ, on_hand_qty, batch_status |
|---|---|---|---|
| 35 | 库存调整单 | `stock_adjustment` | **adjustment_no**, location_id→1, operator_id→4, adjustment_type, adjustment_reason, adjusted_at |
| 36 | 库存流水 | `stock_ledger` | **ledger_id**, stock_item_id→34(AK), change_type, change_qty, occurred_at |
| 37 | 销售记账来源 | `ledger_src_sale` | **ledger_id**→36, order_no→24 |
| 38 | 收货记账来源 | `ledger_src_receipt` | **ledger_id**→36, (receipt_no, line_no)→19 |
| 39 | 退货记账来源 | `ledger_src_return` | **ledger_id**→36, return_item_id→31(AK) |
| 40 | 调整记账来源 | `ledger_src_adjustment` | **ledger_id**→36, adjustment_no→35 |

建表拓扑顺序：1→2,3→4→5→6→7→8→9,10→11→12→13,14,15→16→17→18→34→19→20→21,22→23→24→25→26,27→28,29→30→31→32→33→35→36→37–40（`实收明细` 不依赖批次库存，顺序仅为脚本分组可读性，可再调整）。

---

## 3. 第二层 CHECK（表内、确定性）要点
- `sales_order`：`(card_no IS NULL) <> (buyer_id IS NULL)`（C08 XOR）；`(zone_id IS NULL) = (address_snapshot IS NULL)`；无区域⇒必须有收银工号、有区域⇒收银工号为空；非会员⇒必须有区域（非会员只能线上）；`shipping_fee ≥ 0`
- `return_item`：`requested_qty > 0`，`approved_qty BETWEEN 0 AND requested_qty`；`goods_receipt_item`：合格⇔`created_batch_no` 非空
- `product_batch.expiry_date ≥ production_date`；`membership_period.period_end > period_start`；`supply_agreement.termination_date IS NULL OR ≥ effective_date`
- `product_sku`：`member_price ≤ non_member_price`，价格/阈值非负；`member_card`：主卡关系为“本人”、亲友卡关系非空
- `stock_ledger`：入库类型（收货入库/退货入库/盘盈）`change_qty > 0`，出库类型（销售出库/退货报损/盘亏/报损）`< 0`
- 所有状态/枚举列用 `CHECK (col IN (...))`；`batch_inventory.on_hand_qty ≥ 0`（C01）
- 不在 CHECK 里用 `CURDATE()/NOW()`/子查询（MySQL 禁止）——涉及“今天”或跨表的一律放第三层

---

## 4. 索引（除 PK/UK 与外键自动索引外的二级索引）
| 索引 | 列 | 加速场景 |
|---|---|---|
| `idx_card_member_status` | member_card(member_id, card_status) | 验卡、主卡查亲友卡 |
| `idx_sku_category_online` | product_sku(category, online_saleable) | 线上可售商品按品类浏览 |
| `idx_batch_sku_expiry` | product_batch(sku_id, expiry_date) | 选仓 FEFO（先到期先出）、临期预警 |
| `idx_bi_location_status` | batch_inventory(location_id, batch_status) | 单仓可售量汇总 |
| `idx_res_item_status_qty` | stock_reservation(stock_item_id, reservation_status, reserved_qty) | **覆盖索引**：按库存项汇总有效预占量 |
| `idx_sba_item_order` | sales_batch_allocation(stock_item_id, order_no) | 质量批次**正向追溯**受影响订单 |
| `idx_order_card_time` | sales_order(card_no, ordered_at) | 会员消费历史、复购统计 |
| `idx_order_loc_time_status` | sales_order(fulfill_location_id, ordered_at, order_status) | 按地点/渠道/日期经营汇总 |
| `idx_soi_sku` | sales_order_item(sku_id, order_no) | SKU 销量与退货率 |
| `idx_pay_order_status_amt` | payment_record(order_no, payment_status, amount) | **覆盖索引**：订单实收金额 |
| `idx_refund_pay_status_amt` | refund_record(payment_txn_no, refund_status, amount) | 原支付累计退款限额校验 |
| `idx_refund_return_status_amt` | refund_record(return_no, refund_status, amount) | 退货单退款金额 |
| `idx_ro_order_status` | return_order(order_no, return_status) | 原订单下进行中的退货 |
| `idx_gri_poitem_result_qty` | goods_receipt_item(po_item_id, line_result, received_qty) | **覆盖索引**：采购行已收数量 |
| `idx_ledger_item_time` / `idx_ledger_time_type` | stock_ledger(stock_item_id, occurred_at) / (occurred_at, change_type) | 批次流水对账 / 日流水报表 |
| `idx_qual_supplier_valid` | supplier_qualification(supplier_id, review_result, valid_until) | 下采购单时资质有效性校验 |
| `idx_agree_sku_date` | supply_agreement(sku_id, effective_date) | 按 SKU 找有效供货商 |
| `idx_alert_loc_sku_status` | replenishment_alert(location_id, sku_id, alert_status) | 防重复生成待处理提醒 |
| `idx_emp_position_loc` | employee(position, location_id) | 岗位与地点权限校验 |

---

## 5. 视图（3.4 节派生量，全部“先按粒度聚合再连接”）
| 视图 | 内容 |
|---|---|
| `v_location_type` | 地点 → 门店/云仓（ISA 推导） |
| `v_batch_inventory_available` | 库存项：在库量、**有效预占量**、**可售余额**、SKU、到期日、是否可售（状态可售且未过期） |
| `v_location_sku_available` | 地点 × SKU 的可售合计（选仓、补货） |
| `v_order_summary` | 订单**渠道**、**顾客类型**、**价格类型**、商品金额、运费、**实收金额**（成功支付）、已退款金额 |
| `v_order_item_return_stats` | 订单行**已退数量**（已结算退货单核准量）、**已退金额**（成功退款分摊）、剩余可退 |
| `v_sales_batch_source` | 实际销售批次 + **登记来源**（收银结账/拣货出库） |
| `v_return_summary` | 退货单**渠道**（按原订单）+ **退款金额**（成功退款合计） |
| `v_po_item_received` | 采购行**已收数量**（合格实收）、未收数量 |
| `v_batch_trace_backward` | **反向追溯**：批次 → 厂商、实收行（来货批号/实测条件）、验收单/验收员、采购单、供应商 |
| `v_batch_trace_forward` | **正向追溯**：批次 → 各地点剩余库存 + 受影响订单/订单行/会员卡或购买人/售出数量 |
| `v_card_validity_today` | 会员卡今日是否有效（调用 `fn_is_card_valid`） |
| `v_replenishment_candidates` | 可售量 < 补货阈值的地点×SKU |
| `v_audit_ledger_source` / `v_audit_on_hand` | 审计：流水来源≠恰一个 / 在库量≠流水累计（正常应为空） |
| `v_mgr_channel_sales_daily`、`v_mgr_sku_return_rate` | 运营经理经营汇总（渠道日营收、SKU 退货率） |

## 6. 函数
`fn_location_type(loc)`、`fn_is_card_valid(card, date)`（卡正常+已激活+会籍有效+日期落在某周期内，R01）、`fn_storage_compatible(loc_cond, sku_cond)`、`fn_get_batch_available(stock_item_id)`、`fn_get_warehouse_sku_available(loc, sku)`（仅可售且未过期批次）、`fn_order_paid_amount(order)`、`fn_returnable_qty(allocation_id)`（售出 − 已核准 − 待处理申请，合并并发未完结申请）

## 7. 触发器（约 24 个，均不修改自身触发表，规避 ERROR 1442）
| 类别 | 触发器 |
|---|---|
| 渠道/订单 | `trg_sales_order_bi`（地点类型⇔区域/收银工号一致、云仓覆盖、门店单须有效卡与收银岗）、`trg_sales_order_bu`（**状态机**）、`trg_sales_order_item_bi`（线上可售、限会员商品拦截非会员）、`trg_delivery_order_bi`（仅线上订单） |
| 预占/出库 | `trg_stock_reservation_bi/bu`（地点=履约地点、批次SKU=行SKU、**有效预占 ≤ 在库量**、状态只能 有效→已释放/已扣减）、`trg_sales_batch_alloc_bi`（地点/SKU 一致、累计售出 ≤ 行数量）、`trg_batch_inventory_bu`（在库量 ≥ 有效预占） |
| 流水 | `trg_stock_ledger_ai`（按流水**自动更新在库量**，改的是另一张表）、`trg_ledger_src_{sale,receipt,return,adjustment}_bi`（**四选一互斥** + 变动类型与来源匹配 + 地点/批次与来源单据一致） |
| 采购/验收 | `trg_purchase_order_bi`（供应商已准入+资质有效）、`trg_po_item_bi`（下单日存在有效供货协议）、`trg_goods_receipt_item_bi`（同一采购单、批次 SKU 一致、实测条件匹配、**累计合格 ≤ 采购量**）、`trg_supply_agreement_bi/bu`（**区间不重叠**）、`trg_membership_period_bi`（周期不重叠、缴费卡属同一会员） |
| 退货/退款 | `trg_return_item_bi/bu`（分摊行属于原订单、**累计核准+待处理 ≤ 售出量**）、`trg_refund_record_bi`（原支付属同一订单、**原支付累计退款 ≤ 支付额**、订单累计 ≤ 实付）、`trg_refund_allocation_bi`（退货行属本退款单、**行累计退款 ≤ 行成交额**） |
| 防删 | `trg_stock_ledger_bd`、`trg_payment_record_bd`、`trg_refund_record_bd`、`trg_membership_payment_bd`、`trg_sales_order_bd`（已入账单据禁止物理删除） |

> “每条流水恰有一个来源（全覆盖）”无法在 MySQL 中做延迟约束，改由**存储过程在同一事务内成对写入**流水与来源 + 审计视图兜底，报告中如实说明。

## 8. 存储过程（事务 + `FOR UPDATE` + `EXIT HANDLER … ROLLBACK; RESIGNAL`）
| 过程 | 业务（对应 F 编号） |
|---|---|
| `sp_open_membership` / `sp_renew_membership` / `sp_add_family_card` | 办卡（会员+主卡+缴费+周期）、续费（缴费+新周期，起点=原周期止次日）、亲友卡（F02） |
| `sp_store_checkout` | 门店验卡→订单/明细（会员价快照）→支付→登记实际批次→`销售出库`流水+来源（F01、F03–F06，R01–R03） |
| `sp_online_place_order` | 会员/非会员识别→地址覆盖→存储条件→**锁定候选仓批次后**判单仓可售→建待支付订单→按 FEFO **游标**逐批预占（F08–F12，R04–R06） |
| `sp_online_pay` / `sp_online_pay_failed` | 成功支付推进至已支付，失败尝试保留待支付和预占，可用新流水重试（F13） |
| `sp_online_cancel_order` | 出库前取消：释放预占、已支付则支付状态置“已撤销”、订单 → 已取消（F14，R07） |
| `sp_online_pick_and_ship` / `sp_confirm_delivery` | 预占转实际销售批次、扣减在库量并记流水与来源、生成配送单；送达确认（F15–F17） |
| `sp_generate_replenishment_alerts` | **游标**扫描低于阈值的 SKU 生成提醒（F18，R08） |
| `sp_receive_goods` | 分批验收：写验收单/实收行，合格行建批次档案+批次库存+`收货入库`流水，拒收行只留证据；更新采购单状态、关闭关联提醒（F20–F21，R09，C05） |
| `sp_apply_return` | 时限（30 天）+ 累计可退校验（含待处理申请）→ 退货单（线上待审核/线下待查验），订单 → 退货中（F22、F27–F28） |
| `sp_review_return` / `sp_receive_return_qc` / `sp_store_inspect_return` | 线上审核、签收、逐行质检后推进待退款，线下现场查验（F23–F24、F28） |
| `sp_refund_return` | 锁退货单与原支付→复核余额→退款记录+退款分摊→可售“退货入库”/不可售“退货入库+退货报损”→退货单已结算→订单状态推进（F25–F26、F29–F30，R10–R14） |
| `sp_stock_adjustment` | 盘盈/盘亏/报损：调整单+流水+来源（5.3） |

多行入参用 MySQL 8 的 **JSON + `JSON_TABLE`** 传入（如 `'[{"sku":"SKU00001","qty":2}]'`）；过程均带可选 `p_at DATETIME`（NULL 取 `NOW()`），使种子数据能按历史时间回放。

## 9. 角色与最小权限（`06_security_roles_grants.sql`）
| 角色 | 岗位 | 主要权限 |
|---|---|---|
| `r_membership_clerk` | 会籍业务员 | 会员/卡/周期/缴费 SELECT；EXECUTE 办卡/续费/亲友卡；`fn_is_card_valid` |
| `r_cashier` | 门店收银员 | SKU、门店可售视图 SELECT；EXECUTE `sp_store_checkout`、`sp_apply_return`、`sp_store_inspect_return` |
| `r_picker` | 云仓拣货出库员 | 预占/订单行/云仓库存视图 SELECT；EXECUTE 拣货出库、送达确认 |
| `r_inventory_mgr` | 库存管理员 | 库存表与视图 SELECT；UPDATE `batch_inventory(batch_status)`、`product_sku(reorder_threshold)`；EXECUTE 盘点调整、补货提醒 |
| `r_purchaser` | 采购员 | 供应商/资质/协议/采购单/明细 SELECT/INSERT/UPDATE；提醒 UPDATE(alert_status, po_no) |
| `r_receiver` | 收货验收员 | 采购单、`v_po_item_received` SELECT；EXECUTE `sp_receive_goods` |
| `r_after_sales` | 售后专员 | 退货/退款表 SELECT；EXECUTE 审核、质检、**退款**（退款表与退款过程只对此角色开放） |
| `r_ops_manager` | 运营经理 | 仅汇总视图 SELECT |
| `r_dba` | 系统管理员 | `ALL ON sams_ops.* WITH GRANT OPTION` |
| `r_online_app`（附加） | 线上订单系统接口账号 | EXECUTE 线上下单/支付/取消/退货申请 |

每角色建一个演示用户（`CREATE USER … IDENTIFIED BY …` → `GRANT role` → `SET DEFAULT ROLE`），附 `SHOW GRANTS` 与“越权被拒”测试语句。过程以 `SQL SECURITY DEFINER` 运行，因此岗位只需 EXECUTE 不需底层表写权限；过程内部还会再核对经办工号的岗位。

## 10. 演示数据与测试闭环（`04_seed_data.sql`、`05_queries_and_dml.sql`）
- 1 城市（杭州）、门店 `ST001`（全温层）、云仓 `WH001`（全温层）、`WH002`（常温/冷藏，**无冷冻**，用于演示选仓排除）；4 个配送区域（一个仅 WH001 覆盖、一个两仓共覆盖、一个超区）
- 9 类岗位约 18 名员工；6 名会员（含 1 名**会籍已过期**）、9 张卡（含亲友卡）；2 名非会员购买人
- 15 个 SKU（常温/冷藏/冷冻、含**仅会员可购**、含不可线上销售）；5 家厂商、4 家供应商（含 1 家资质过期/暂停合作）、供货协议含续签历史
- 主线：冷藏鲜牛奶批次 `B…` 由供应商分 2 次到货（一次部分拒收）→ 门店 + 两仓入库 → 同一会籍主卡门店买、亲友卡线上买（多批次凑单）→ 发现质量问题 → 正向查受影响订单、反向查供应商/验收员 → 线上单品退货（可售回库）+ 线下整单退货（报损）→ 退款分摊
- 异常测试（每条注明预期错误码/消息）：过期会籍结账失败、XOR 违反、超区下单、冷冻品选 WH002 失败、非会员买限会员商品、**并发抢最后一件**（双会话脚本）、取消释放库存、累计退货超量、超出退货时限、退款超原支付、供货协议区间重叠、删除已入账流水、越权退款

---

## 需要您确认的 5 个口径
1. **线下退款经办人**：第 1 章写“收银员当场退款”，但您要求“退款只对售后岗位开放”。我的处理：线下退货**查验**可由收银员或售后专员执行，**退款**一律由售后专员（门店服务台）经办。可以吗？
2. **地点存储条件**取值用能力等级：`常温` / `常温/冷藏` / `常温/冷藏/冷冻`（单值、原子），用 `fn_storage_compatible` 判断是否包含 SKU 的条件。
3. **不可售退货的记账**：写一对流水“退货入库 +q、退货报损 −q”（同一来源退货行，净额 0，实物不进可售库存且留痕）。
4. **订单状态机**：`待支付→已支付→已出库→已完成`，`待支付/已支付→已取消`，`已完成→退货中→已退货`；部分退货结算或驳回后 `退货中→已完成`。出库前取消已支付订单时把支付记录置“已撤销”（不经退货单）。
5. 额外增设 **`r_online_app` 线上订单系统接口角色**（9 个岗位里没有“顾客下单”的执行主体）。

确认后我将按 01→07 顺序生成全部文件，并请您批准以绕过沙箱方式在本地临时 MySQL 8.4 实例上真实执行全部脚本（另附 Python 静态一致性校验脚本）。
