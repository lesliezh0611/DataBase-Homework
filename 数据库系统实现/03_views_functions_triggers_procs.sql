-- ============================================================================
-- 浙江大学《分布式文件系统及数据库技术》第一次大作业 · 第4章 数据库系统实现
-- 脚本名称：03_views_functions_triggers_procs.sql
-- 目标 DBMS：MySQL 8.0+
-- 说明：严格落实《第3章-逻辑结构设计.md》3.4节“存快照、算派生”原则与 3.5节第三层业务约束：
--       Part 1. 自定义函数（7 个：验卡、温层兼容、批次/单仓可售余额、订单实收、可退余量等）
--       Part 2. 核心派生视图与经营/审计视图（16 个：先按各自粒度聚合再外连接补零，防重复求和）
--       Part 3. 触发器（26 个：跨表一致性、流水自动改在库量、四选一来源互斥、防超退/防超付、防删）
--       Part 4. 事务与并发控制存储过程（15 个：START TRANSACTION + FOR UPDATE + EXIT HANDLER）
-- ============================================================================

SET NAMES utf8mb4;
USE sams_ops;

-- ============================================================================
-- Part 1. 自定义函数（FUNCTION）—— 对照 Lecture 6 规范
-- ============================================================================

DROP FUNCTION IF EXISTS fn_location_type;
DROP FUNCTION IF EXISTS fn_storage_compatible;
DROP FUNCTION IF EXISTS fn_is_card_valid;
DROP FUNCTION IF EXISTS fn_get_batch_available;
DROP FUNCTION IF EXISTS fn_get_warehouse_sku_available;
DROP FUNCTION IF EXISTS fn_order_paid_amount;
DROP FUNCTION IF EXISTS fn_returnable_qty;

DELIMITER $$

-- 1.1 根据 ISA 子表推导库存地点类型（'门店' / '云仓' / NULL）
CREATE FUNCTION fn_location_type(p_location_id VARCHAR(16))
RETURNS VARCHAR(10)
READS SQL DATA
BEGIN
    IF EXISTS (SELECT 1 FROM store WHERE location_id = p_location_id) THEN
        RETURN '门店';
    ELSEIF EXISTS (SELECT 1 FROM cloud_warehouse WHERE location_id = p_location_id) THEN
        RETURN '云仓';
    END IF;
    RETURN NULL;
END$$

-- 1.2 判断库存地点存储能力是否兼容商品 SKU 的标准存储条件
-- 地点能力三档：'常温' < '常温/冷藏' < '常温/冷藏/冷冻'
CREATE FUNCTION fn_storage_compatible(
    p_loc_storage VARCHAR(30),
    p_sku_storage VARCHAR(20)
)
RETURNS TINYINT(1)
DETERMINISTIC
BEGIN
    IF p_loc_storage = '常温/冷藏/冷冻' AND p_sku_storage IN ('常温', '冷藏', '冷冻') THEN
        RETURN 1;
    ELSEIF p_loc_storage = '常温/冷藏' AND p_sku_storage IN ('常温', '冷藏') THEN
        RETURN 1;
    ELSEIF p_loc_storage = '常温' AND p_sku_storage = '常温' THEN
        RETURN 1;
    END IF;
    RETURN 0;
END$$

-- 1.3 验卡函数（F01 / R01）：卡状态=正常 + 已激活 + 会员会籍有效 + 指定日期落在某会籍周期内
CREATE FUNCTION fn_is_card_valid(
    p_card_no    VARCHAR(20),
    p_check_date DATE
)
RETURNS TINYINT(1)
READS SQL DATA
BEGIN
    DECLARE v_cnt INT DEFAULT 0;
    DECLARE v_dt  DATE;
    SET v_dt = COALESCE(p_check_date, CURDATE());

    SELECT COUNT(*) INTO v_cnt
    FROM member_card AS mc
    JOIN member AS m
      ON m.member_id = mc.member_id
    JOIN membership_period AS mp
      ON mp.member_id = m.member_id
    WHERE mc.card_no = p_card_no
      AND mc.card_status = '正常'
      AND mc.activation_status = '已激活'
      AND m.membership_status = '有效'
      AND v_dt BETWEEN mp.period_start AND mp.period_end;

    RETURN IF(v_cnt > 0, 1, 0);
END$$

-- 1.4 查询单个库存项（地点×批次）的实时可售余额 = 在库量 - 有效预占量（C01）
CREATE FUNCTION fn_get_batch_available(p_stock_item_id BIGINT)
RETURNS INT
READS SQL DATA
BEGIN
    DECLARE v_on_hand  INT DEFAULT 0;
    DECLARE v_reserved INT DEFAULT 0;

    SELECT COALESCE(on_hand_qty, 0) INTO v_on_hand
    FROM batch_inventory
    WHERE stock_item_id = p_stock_item_id;

    SELECT COALESCE(SUM(reserved_qty), 0) INTO v_reserved
    FROM stock_reservation
    WHERE stock_item_id = p_stock_item_id
      AND reservation_status = '有效';

    RETURN v_on_hand - v_reserved;
END$$

-- 1.5 查询单地点（门店或云仓）某 SKU 的总可售量（F10 选仓 / F18 补货）
-- 仅累加：批次状态 IN ('正常可售','临期预警')、未过期、且地点温层兼容该 SKU 的批次余额
CREATE FUNCTION fn_get_warehouse_sku_available(
    p_location_id VARCHAR(16),
    p_sku_id      VARCHAR(16),
    p_as_of_date  DATE
)
RETURNS INT
READS SQL DATA
BEGIN
    DECLARE v_total INT DEFAULT 0;
    DECLARE v_dt    DATE;
    SET v_dt = COALESCE(p_as_of_date, CURDATE());

    SELECT COALESCE(SUM(bi.on_hand_qty - COALESCE(res.active_reserved_qty, 0)), 0)
    INTO v_total
    FROM batch_inventory AS bi
    JOIN inventory_location AS il
      ON il.location_id = bi.location_id
    JOIN product_batch AS pb
      ON pb.batch_no = bi.batch_no
    JOIN product_sku AS ps
      ON ps.sku_id = pb.sku_id
    LEFT JOIN (
        SELECT stock_item_id, SUM(reserved_qty) AS active_reserved_qty
        FROM stock_reservation
        WHERE reservation_status = '有效'
        GROUP BY stock_item_id
    ) AS res
      ON res.stock_item_id = bi.stock_item_id
    WHERE bi.location_id = p_location_id
      AND pb.sku_id = p_sku_id
      AND bi.batch_status IN ('正常可售', '临期预警')
      AND pb.expiry_date >= v_dt
      AND fn_storage_compatible(il.storage_condition, ps.storage_condition) = 1;

    RETURN v_total;
END$$

-- 1.6 查询订单实收金额（退款前成功支付总额，3.4节口径）
CREATE FUNCTION fn_order_paid_amount(p_order_no VARCHAR(24))
RETURNS DECIMAL(12,2)
READS SQL DATA
BEGIN
    DECLARE v_paid DECIMAL(12,2) DEFAULT 0.00;
    SELECT COALESCE(SUM(amount), 0.00) INTO v_paid
    FROM payment_record
    WHERE order_no = p_order_no
      AND payment_status = '支付成功';
    RETURN v_paid;
END$$

-- 1.7 查询某条实际销售分摊（allocation_id）当前剩余可申请退货数量（3.5节并发防超退）
-- 合并扣减：已完结/已质检的核准数量 + 尚未完结（待审核/待查验/待寄回/已签收待质检）的申请数量
CREATE FUNCTION fn_returnable_qty(p_allocation_id BIGINT)
RETURNS INT
READS SQL DATA
BEGIN
    DECLARE v_sold     INT DEFAULT 0;
    DECLARE v_occupied INT DEFAULT 0;

    SELECT COALESCE(sold_qty, 0) INTO v_sold
    FROM sales_batch_allocation
    WHERE allocation_id = p_allocation_id;

    SELECT COALESCE(SUM(
        CASE
            WHEN ro.return_status IN ('待退款', '已结算') THEN COALESCE(ri.approved_qty, ri.requested_qty)
            ELSE ri.requested_qty
        END
    ), 0)
    INTO v_occupied
    FROM return_item AS ri
    JOIN return_order AS ro
      ON ro.return_no = ri.return_no
    WHERE ri.allocation_id = p_allocation_id
      AND ro.return_status <> '已驳回';

    RETURN GREATEST(v_sold - v_occupied, 0);
END$$

DELIMITER ;


-- ============================================================================
-- Part 2. 视图（VIEW）—— 严格实现 3.4 节全部派生属性与正反向追溯、经营汇总、数据审计
-- 重要原则：凡涉及一对多关联求和，一律在子查询/派生表中按各自粒度先 GROUP BY 再 LEFT JOIN，
--           用 COALESCE(..., 0) 外连接补零，彻底杜绝笛卡尔膨胀导致的金额/数量重复累加。
-- ============================================================================

-- 2.1 库存地点类型派生视图（ISA 继承还原）
CREATE OR REPLACE VIEW v_location_type AS
SELECT
    il.location_id,
    il.location_name,
    CASE
        WHEN s.location_id IS NOT NULL THEN '门店'
        WHEN cw.location_id IS NOT NULL THEN '云仓'
        ELSE '未分类异常'
    END AS location_type,
    il.address,
    il.storage_condition,
    COALESCE(s.business_hours, cw.fulfillment_window) AS service_hours,
    COALESCE(s.stock_capacity, cw.storage_capacity)   AS max_capacity
FROM inventory_location AS il
LEFT JOIN store AS s
  ON s.location_id = il.location_id
LEFT JOIN cloud_warehouse AS cw
  ON cw.location_id = il.location_id;

-- 2.2 批次库存可售余额视图（3.4节：预占量、可售余额 = 在库量 - 有效预占量）
CREATE OR REPLACE VIEW v_batch_inventory_available AS
SELECT
    bi.stock_item_id,
    bi.location_id,
    vlt.location_name,
    vlt.location_type,
    bi.batch_no,
    pb.sku_id,
    ps.product_name,
    ps.category,
    ps.storage_condition                              AS sku_storage_condition,
    pb.production_date,
    pb.expiry_date,
    bi.batch_status,
    bi.on_hand_qty,
    COALESCE(res.active_reserved_qty, 0)              AS reserved_qty,
    (bi.on_hand_qty - COALESCE(res.active_reserved_qty, 0)) AS available_qty,
    CASE
        WHEN bi.batch_status IN ('正常可售', '临期预警')
             AND pb.expiry_date >= CURDATE()
             AND fn_storage_compatible(vlt.storage_condition, ps.storage_condition) = 1
        THEN 1 ELSE 0
    END                                               AS is_currently_saleable
FROM batch_inventory AS bi
JOIN v_location_type AS vlt
  ON vlt.location_id = bi.location_id
JOIN product_batch AS pb
  ON pb.batch_no = bi.batch_no
JOIN product_sku AS ps
  ON ps.sku_id = pb.sku_id
LEFT JOIN (
    SELECT
        stock_item_id,
        SUM(reserved_qty) AS active_reserved_qty
    FROM stock_reservation
    WHERE reservation_status = '有效'
    GROUP BY stock_item_id
) AS res
  ON res.stock_item_id = bi.stock_item_id;

-- 2.3 地点 × SKU 可售库存汇总视图（支撑选仓 F10 与补货预警 F18，外连接补零）
CREATE OR REPLACE VIEW v_location_sku_available AS
SELECT
    vlt.location_id,
    vlt.location_name,
    vlt.location_type,
    vlt.storage_condition                         AS location_storage_condition,
    ps.sku_id,
    ps.product_name,
    ps.category,
    ps.storage_condition                          AS sku_storage_condition,
    ps.online_saleable,
    ps.member_only,
    ps.reorder_threshold,
    COALESCE(agg.total_on_hand_qty, 0)            AS total_on_hand_qty,
    COALESCE(agg.total_reserved_qty, 0)           AS total_reserved_qty,
    COALESCE(agg.saleable_available_qty, 0)       AS saleable_available_qty
FROM v_location_type AS vlt
CROSS JOIN product_sku AS ps
LEFT JOIN (
    SELECT
        location_id,
        sku_id,
        SUM(on_hand_qty)  AS total_on_hand_qty,
        SUM(reserved_qty) AS total_reserved_qty,
        SUM(CASE WHEN is_currently_saleable = 1 THEN available_qty ELSE 0 END) AS saleable_available_qty
    FROM v_batch_inventory_available
    GROUP BY location_id, sku_id
) AS agg
  ON agg.location_id = vlt.location_id
 AND agg.sku_id = ps.sku_id
WHERE fn_storage_compatible(vlt.storage_condition, ps.storage_condition) = 1;

-- 2.4 销售订单核心派生视图（3.4节：订单渠道、顾客类型、价格类型、商品总额、实收金额、累计已退金额）
-- 注意：订单明细、支付记录、退款记录三者先各自按 order_no 独立聚合，再与订单头表连接！
CREATE OR REPLACE VIEW v_order_summary AS
SELECT
    so.order_no,
    CASE
        WHEN vlt.location_type = '门店' THEN '线下门店'
        WHEN vlt.location_type = '云仓' THEN '线上云仓'
        ELSE '未知渠道'
    END                                                    AS order_channel,
    CASE
        WHEN so.card_no IS NOT NULL THEN '会员'
        ELSE '非会员'
    END                                                    AS customer_type,
    CASE
        WHEN so.card_no IS NOT NULL THEN '会员价'
        ELSE '非会员价'
    END                                                    AS price_type,
    so.card_no,
    mc.member_id,
    COALESCE(mc.holder_name, gb.buyer_name)                AS customer_name,
    so.buyer_id,
    so.fulfill_location_id,
    vlt.location_name                                      AS fulfill_location_name,
    so.zone_id,
    so.cashier_id,
    so.ordered_at,
    COALESCE(itm.items_amount, 0.00)                       AS items_amount,
    so.shipping_fee,
    (COALESCE(itm.items_amount, 0.00) + so.shipping_fee)   AS payable_amount,
    COALESCE(pay.paid_amount, 0.00)                        AS paid_amount,
    COALESCE(ref.refunded_amount, 0.00)                    AS refunded_amount,
    (COALESCE(pay.paid_amount, 0.00) - COALESCE(ref.refunded_amount, 0.00)) AS net_received_amount,
    so.address_snapshot,
    so.order_status
FROM sales_order AS so
JOIN v_location_type AS vlt
  ON vlt.location_id = so.fulfill_location_id
LEFT JOIN member_card AS mc
  ON mc.card_no = so.card_no
LEFT JOIN guest_buyer AS gb
  ON gb.buyer_id = so.buyer_id
LEFT JOIN (
    SELECT
        order_no,
        SUM(quantity * deal_price) AS items_amount
    FROM sales_order_item
    GROUP BY order_no
) AS itm
  ON itm.order_no = so.order_no
LEFT JOIN (
    SELECT
        order_no,
        SUM(amount) AS paid_amount
    FROM payment_record
    WHERE payment_status = '支付成功'
    GROUP BY order_no
) AS pay
  ON pay.order_no = so.order_no
LEFT JOIN (
    SELECT
        ro.order_no,
        SUM(rr.amount) AS refunded_amount
    FROM refund_record AS rr
    JOIN return_order AS ro
      ON ro.return_no = rr.return_no
    WHERE rr.refund_status = '退款成功'
    GROUP BY ro.order_no
) AS ref
  ON ref.order_no = so.order_no;

-- 2.5 订单明细已退数量与已退金额视图（3.4节：先按退货明细核准量聚合，再与退款分摊聚合独立连接）
-- 严格保证：即使同一条退货明细被分两笔退款分摊，核准数量也绝不重复累加！
CREATE OR REPLACE VIEW v_order_item_return_stats AS
SELECT
    soi.order_no,
    soi.line_no,
    soi.sku_id,
    ps.product_name,
    soi.quantity                                            AS ordered_qty,
    soi.deal_price,
    (soi.quantity * soi.deal_price)                         AS line_deal_amount,
    COALESCE(ret_qty.settled_returned_qty, 0)               AS returned_qty,
    (soi.quantity - COALESCE(ret_qty.settled_returned_qty, 0)) AS remaining_qty,
    COALESCE(ret_amt.refunded_line_amount, 0.00)            AS returned_amount,
    ((soi.quantity * soi.deal_price) - COALESCE(ret_amt.refunded_line_amount, 0.00)) AS remaining_refundable_amount
FROM sales_order_item AS soi
JOIN product_sku AS ps
  ON ps.sku_id = soi.sku_id
LEFT JOIN (
    -- 粒度1：仅按已结算退货单中的退货明细聚合核准数量（每条退货明细只计1次）
    SELECT
        sba.order_no,
        sba.line_no,
        SUM(ri.approved_qty) AS settled_returned_qty
    FROM return_item AS ri
    JOIN return_order AS ro
      ON ro.return_no = ri.return_no
    JOIN sales_batch_allocation AS sba
      ON sba.allocation_id = ri.allocation_id
    WHERE ro.return_status = '已结算'
    GROUP BY sba.order_no, sba.line_no
) AS ret_qty
  ON ret_qty.order_no = soi.order_no
 AND ret_qty.line_no = soi.line_no
LEFT JOIN (
    -- 粒度2：经由成功退款记录 -> 退款分摊 -> 退货明细 -> 实际销售批次 聚合已退金额
    SELECT
        sba.order_no,
        sba.line_no,
        SUM(ra.allocated_amount) AS refunded_line_amount
    FROM refund_allocation AS ra
    JOIN refund_record AS rr
      ON rr.refund_no = ra.refund_no
    JOIN return_item AS ri
      ON ri.return_item_id = ra.return_item_id
    JOIN sales_batch_allocation AS sba
      ON sba.allocation_id = ri.allocation_id
    WHERE rr.refund_status = '退款成功'
    GROUP BY sba.order_no, sba.line_no
) AS ret_amt
  ON ret_amt.order_no = soi.order_no
 AND ret_amt.line_no = soi.line_no;

-- 2.6 实际销售批次登记来源派生视图（3.4节：门店=收银结账，云仓=拣货出库）
CREATE OR REPLACE VIEW v_sales_batch_source AS
SELECT
    sba.allocation_id,
    sba.order_no,
    sba.line_no,
    sba.stock_item_id,
    bi.location_id,
    vlt.location_name,
    bi.batch_no,
    pb.sku_id,
    ps.product_name,
    sba.sold_qty,
    CASE
        WHEN vlt.location_type = '门店' THEN '收银结账'
        WHEN vlt.location_type = '云仓' THEN '拣货出库'
        ELSE '未知来源'
    END AS registration_source,
    so.ordered_at
FROM sales_batch_allocation AS sba
JOIN sales_order AS so
  ON so.order_no = sba.order_no
JOIN batch_inventory AS bi
  ON bi.stock_item_id = sba.stock_item_id
JOIN v_location_type AS vlt
  ON vlt.location_id = bi.location_id
JOIN product_batch AS pb
  ON pb.batch_no = bi.batch_no
JOIN product_sku AS ps
  ON ps.sku_id = pb.sku_id;

-- 2.7 退货单渠道与退款总额派生视图（3.4节：退货渠道一律按原销售订单还原）
CREATE OR REPLACE VIEW v_return_summary AS
SELECT
    ro.return_no,
    ro.order_no,
    CASE
        WHEN orig_loc.location_type = '门店' THEN '线下退货'
        ELSE '线上退货'
    END                                  AS return_channel,
    ro.receive_location_id,
    rec_loc.location_name                AS receive_location_name,
    ro.inspector_id,
    ro.applied_at,
    ro.reason,
    ro.review_result,
    ro.reject_reason,
    ro.signed_at,
    ro.return_status,
    COALESCE(itm.total_requested_qty, 0) AS total_requested_qty,
    COALESCE(itm.total_approved_qty, 0)  AS total_approved_qty,
    COALESCE(rf.refunded_amount, 0.00)   AS refund_amount
FROM return_order AS ro
JOIN sales_order AS so
  ON so.order_no = ro.order_no
JOIN v_location_type AS orig_loc
  ON orig_loc.location_id = so.fulfill_location_id
LEFT JOIN v_location_type AS rec_loc
  ON rec_loc.location_id = ro.receive_location_id
LEFT JOIN (
    SELECT
        return_no,
        SUM(requested_qty)             AS total_requested_qty,
        SUM(COALESCE(approved_qty, 0)) AS total_approved_qty
    FROM return_item
    GROUP BY return_no
) AS itm
  ON itm.return_no = ro.return_no
LEFT JOIN (
    SELECT
        return_no,
        SUM(amount) AS refunded_amount
    FROM refund_record
    WHERE refund_status = '退款成功'
    GROUP BY return_no
) AS rf
  ON rf.return_no = ro.return_no;

-- 2.8 采购明细已收数量派生视图（3.4节：仅累加合格实收明细，拒收不计入，外连接补零）
CREATE OR REPLACE VIEW v_po_item_received AS
SELECT
    poi.po_item_id,
    poi.po_no,
    poi.line_no,
    po.supplier_id,
    sup.supplier_name,
    po.target_location_id,
    po.po_status,
    poi.sku_id,
    ps.product_name,
    poi.order_qty,
    COALESCE(rcv.qualified_received_qty, 0)               AS received_qty,
    COALESCE(rcv.rejected_qty, 0)                         AS rejected_qty,
    (poi.order_qty - COALESCE(rcv.qualified_received_qty, 0)) AS pending_qty
FROM purchase_order_item AS poi
JOIN purchase_order AS po
  ON po.po_no = poi.po_no
JOIN supplier AS sup
  ON sup.supplier_id = po.supplier_id
JOIN product_sku AS ps
  ON ps.sku_id = poi.sku_id
LEFT JOIN (
    SELECT
        po_item_id,
        SUM(CASE WHEN line_result = '合格' THEN received_qty ELSE 0 END) AS qualified_received_qty,
        SUM(CASE WHEN line_result = '拒收' THEN received_qty ELSE 0 END) AS rejected_qty
    FROM goods_receipt_item
    GROUP BY po_item_id
) AS rcv
  ON rcv.po_item_id = poi.po_item_id;

-- 2.9 质量问题批次【反向追溯】视图：批次 -> 生产厂商 -> 实收明细(来货批号/实测温层) -> 验收单/验收员 -> 采购单/供应商
CREATE OR REPLACE VIEW v_batch_trace_backward AS
SELECT
    pb.batch_no,
    pb.sku_id,
    ps.product_name,
    ps.storage_condition          AS standard_storage_condition,
    pb.production_date,
    pb.expiry_date,
    mfr.manufacturer_id,
    mfr.manufacturer_name,
    mfr.production_license_no,
    mfr.origin,
    gr.receipt_no,
    gri.line_no                   AS receipt_line_no,
    gri.supplier_lot_no,
    gri.received_qty,
    gri.measured_storage_condition,
    gr.received_location_id,
    gr.inspector_id,
    emp_ins.employee_name         AS inspector_name,
    gr.inspected_at,
    po.po_no,
    po.purchaser_id,
    sup.supplier_id,
    sup.supplier_name,
    sup.credit_code               AS supplier_credit_code
FROM product_batch AS pb
JOIN product_sku AS ps
  ON ps.sku_id = pb.sku_id
JOIN manufacturer AS mfr
  ON mfr.manufacturer_id = pb.manufacturer_id
LEFT JOIN goods_receipt_item AS gri
  ON gri.created_batch_no = pb.batch_no
LEFT JOIN goods_receipt AS gr
  ON gr.receipt_no = gri.receipt_no
LEFT JOIN employee AS emp_ins
  ON emp_ins.employee_id = gr.inspector_id
LEFT JOIN purchase_order_item AS poi
  ON poi.po_item_id = gri.po_item_id
LEFT JOIN purchase_order AS po
  ON po.po_no = poi.po_no
LEFT JOIN supplier AS sup
  ON sup.supplier_id = po.supplier_id;

-- 2.10 质量问题批次【正向追溯】视图：批次 -> 售出库存地点 -> 受影响销售订单 -> 持卡会员或非会员联系方式
CREATE OR REPLACE VIEW v_batch_trace_forward AS
SELECT
    pb.batch_no,
    pb.sku_id,
    ps.product_name,
    bi.location_id                                  AS sold_from_location_id,
    vlt.location_name                               AS sold_from_location_name,
    vlt.location_type                               AS sold_channel_type,
    bi.on_hand_qty                                  AS current_location_on_hand,
    bi.batch_status                                 AS current_batch_status,
    sba.allocation_id,
    sba.order_no,
    sba.line_no                                     AS order_line_no,
    sba.sold_qty,
    soi.deal_price,
    so.ordered_at,
    so.order_status,
    CASE WHEN so.card_no IS NOT NULL THEN '会员' ELSE '非会员' END AS customer_type,
    so.card_no,
    mc.member_id,
    COALESCE(mc.holder_name, gb.buyer_name)         AS contact_name,
    COALESCE(mc.holder_phone, gb.phone)             AS contact_phone,
    so.address_snapshot
FROM product_batch AS pb
JOIN product_sku AS ps
  ON ps.sku_id = pb.sku_id
JOIN batch_inventory AS bi
  ON bi.batch_no = pb.batch_no
JOIN v_location_type AS vlt
  ON vlt.location_id = bi.location_id
JOIN sales_batch_allocation AS sba
  ON sba.stock_item_id = bi.stock_item_id
JOIN sales_order_item AS soi
  ON soi.order_no = sba.order_no AND soi.line_no = sba.line_no
JOIN sales_order AS so
  ON so.order_no = sba.order_no
LEFT JOIN member_card AS mc
  ON mc.card_no = so.card_no
LEFT JOIN guest_buyer AS gb
  ON gb.buyer_id = so.buyer_id;

-- 2.11 会员卡今日有效性核验视图（供门店收银/会籍业务员快速查询）
CREATE OR REPLACE VIEW v_card_validity_today AS
SELECT
    mc.card_no,
    mc.card_type,
    mc.holder_name,
    mc.relation_to_primary,
    mc.holder_phone,
    mc.card_status,
    mc.activation_status,
    m.member_id,
    m.member_name                  AS primary_member_name,
    m.membership_status,
    cur_mp.membership_type         AS current_membership_type,
    cur_mp.period_start            AS current_period_start,
    cur_mp.period_end              AS current_period_end,
    fn_is_card_valid(mc.card_no, CURDATE()) AS is_valid_today
FROM member_card AS mc
JOIN member AS m
  ON m.member_id = mc.member_id
LEFT JOIN membership_period AS cur_mp
  ON cur_mp.member_id = m.member_id
 AND CURDATE() BETWEEN cur_mp.period_start AND cur_mp.period_end;

-- 2.12 补货候选实时监测视图（F18：可售量 < 补货阈值的地点×SKU）
CREATE OR REPLACE VIEW v_replenishment_candidates AS
SELECT
    vlsa.location_id,
    vlsa.location_name,
    vlsa.location_type,
    vlsa.sku_id,
    vlsa.product_name,
    vlsa.category,
    vlsa.saleable_available_qty,
    vlsa.reorder_threshold,
    (vlsa.reorder_threshold - vlsa.saleable_available_qty) AS shortage_qty
FROM v_location_sku_available AS vlsa
WHERE vlsa.saleable_available_qty < vlsa.reorder_threshold
  AND (vlsa.location_type = '门店' OR vlsa.online_saleable = 1);

-- 2.13 运营经理：渠道×日期经营营收汇总视图（F32，运营经理只读授权目标视图 1）
CREATE OR REPLACE VIEW v_mgr_channel_sales_daily AS
SELECT
    DATE(vos.ordered_at)               AS sales_date,
    vos.order_channel,
    vos.fulfill_location_id,
    vos.fulfill_location_name,
    vos.customer_type,
    COUNT(vos.order_no)                AS order_count,
    SUM(vos.items_amount)              AS gross_merchandise_value,
    SUM(vos.shipping_fee)              AS total_shipping_fee,
    SUM(vos.paid_amount)               AS total_paid_amount,
    SUM(vos.refunded_amount)           AS total_refunded_amount,
    SUM(vos.net_received_amount)       AS total_net_revenue
FROM v_order_summary AS vos
WHERE vos.order_status NOT IN ('待支付', '已取消')
GROUP BY
    DATE(vos.ordered_at),
    vos.order_channel,
    vos.fulfill_location_id,
    vos.fulfill_location_name,
    vos.customer_type;

-- 2.14 运营经理：商品 SKU 销量与退货率汇总视图（F32，运营经理只读授权目标视图 2）
CREATE OR REPLACE VIEW v_mgr_sku_return_rate AS
SELECT
    ps.sku_id,
    ps.product_name,
    ps.category,
    ps.storage_condition,
    COALESCE(SUM(voirs.ordered_qty), 0)          AS total_sold_qty,
    COALESCE(SUM(voirs.line_deal_amount), 0.00)  AS total_sales_amount,
    COALESCE(SUM(voirs.returned_qty), 0)         AS total_returned_qty,
    COALESCE(SUM(voirs.returned_amount), 0.00)   AS total_returned_amount,
    ROUND(
        COALESCE(SUM(voirs.returned_qty), 0) * 100.0
        / NULLIF(SUM(voirs.ordered_qty), 0),
        2
    )                                            AS qty_return_rate_pct
FROM product_sku AS ps
LEFT JOIN (
    SELECT r.*
    FROM v_order_item_return_stats AS r
    JOIN sales_order AS so ON so.order_no = r.order_no
    WHERE so.order_status NOT IN ('待支付', '已取消')
) AS voirs
  ON voirs.sku_id = ps.sku_id
GROUP BY ps.sku_id, ps.product_name, ps.category, ps.storage_condition;

-- 2.15 数据完整性审计视图 A：检验每条库存流水是否在 4 张来源表中合计出现“恰 1 次”（正常应返回 0 行）
CREATE OR REPLACE VIEW v_audit_ledger_source AS
SELECT
    sl.ledger_id,
    sl.stock_item_id,
    sl.change_type,
    sl.change_qty,
    (
        IF(s1.ledger_id IS NOT NULL, 1, 0) +
        IF(s2.ledger_id IS NOT NULL, 1, 0) +
        IF(s3.ledger_id IS NOT NULL, 1, 0) +
        IF(s4.ledger_id IS NOT NULL, 1, 0)
    ) AS source_ref_count
FROM stock_ledger AS sl
LEFT JOIN ledger_src_sale       AS s1 ON s1.ledger_id = sl.ledger_id
LEFT JOIN ledger_src_receipt    AS s2 ON s2.ledger_id = sl.ledger_id
LEFT JOIN ledger_src_return     AS s3 ON s3.ledger_id = sl.ledger_id
LEFT JOIN ledger_src_adjustment AS s4 ON s4.ledger_id = sl.ledger_id
WHERE (
    IF(s1.ledger_id IS NOT NULL, 1, 0) +
    IF(s2.ledger_id IS NOT NULL, 1, 0) +
    IF(s3.ledger_id IS NOT NULL, 1, 0) +
    IF(s4.ledger_id IS NOT NULL, 1, 0)
) <> 1;

-- 2.16 数据完整性审计视图 B：检验批次库存实物在库量是否严格等于库存流水变动累计之和（正常应返回 0 行）
CREATE OR REPLACE VIEW v_audit_on_hand AS
SELECT
    bi.stock_item_id,
    bi.location_id,
    bi.batch_no,
    bi.on_hand_qty,
    COALESCE(SUM(sl.change_qty), 0) AS ledger_sum_qty,
    (bi.on_hand_qty - COALESCE(SUM(sl.change_qty), 0)) AS diff_qty
FROM batch_inventory AS bi
LEFT JOIN stock_ledger AS sl
  ON sl.stock_item_id = bi.stock_item_id
GROUP BY bi.stock_item_id, bi.location_id, bi.batch_no, bi.on_hand_qty
HAVING bi.on_hand_qty <> COALESCE(SUM(sl.change_qty), 0);


-- ============================================================================
-- Part 3. 触发器（TRIGGER）—— 对照 Lecture 9 规范，实现 3.5 节第三层跨表完整性约束
-- 技术要点：所有触发器仅读取自身表或更新【其他表】，严禁对触发表自身做 INSERT/UPDATE/DELETE，
--           从根源上规避 MySQL ERROR 1442 (Can't update table in stored function/trigger)。
-- ============================================================================

DROP TRIGGER IF EXISTS trg_store_bi_isa;
DROP TRIGGER IF EXISTS trg_warehouse_bi_isa;
DROP TRIGGER IF EXISTS trg_mpay_bi_check;
DROP TRIGGER IF EXISTS trg_mperiod_bi_check;
DROP TRIGGER IF EXISTS trg_supply_agree_bi;
DROP TRIGGER IF EXISTS trg_supply_agree_bu;
DROP TRIGGER IF EXISTS trg_po_bi_check;
DROP TRIGGER IF EXISTS trg_poi_bi_check;
DROP TRIGGER IF EXISTS trg_gri_bi_check;
DROP TRIGGER IF EXISTS trg_sales_order_bi;
DROP TRIGGER IF EXISTS trg_sales_order_bu;
DROP TRIGGER IF EXISTS trg_soi_bi_check;
DROP TRIGGER IF EXISTS trg_delivery_bi_check;
DROP TRIGGER IF EXISTS trg_res_bi_check;
DROP TRIGGER IF EXISTS trg_res_bu_check;
DROP TRIGGER IF EXISTS trg_sba_bi_check;
DROP TRIGGER IF EXISTS trg_bi_bu_check;
DROP TRIGGER IF EXISTS trg_ledger_ai_sync_stock;
DROP TRIGGER IF EXISTS trg_lss_bi_mutex;
DROP TRIGGER IF EXISTS trg_lsrec_bi_mutex;
DROP TRIGGER IF EXISTS trg_lsret_bi_mutex;
DROP TRIGGER IF EXISTS trg_lsadj_bi_mutex;
DROP TRIGGER IF EXISTS trg_ri_bi_check;
DROP TRIGGER IF EXISTS trg_ri_bu_check;
DROP TRIGGER IF EXISTS trg_rf_bi_check;
DROP TRIGGER IF EXISTS trg_ra_bi_check;
DROP TRIGGER IF EXISTS trg_ledger_bd_forbid;
DROP TRIGGER IF EXISTS trg_pay_bd_forbid;
DROP TRIGGER IF EXISTS trg_rf_bd_forbid;
DROP TRIGGER IF EXISTS trg_mpay_bd_forbid;
DROP TRIGGER IF EXISTS trg_so_bd_forbid;

DELIMITER $$

-- 3.1 ISA 互斥约束：门店与云仓共享库存地点编号，但同一地点严禁同时登记为门店和云仓
CREATE TRIGGER trg_store_bi_isa
BEFORE INSERT ON store
FOR EACH ROW
BEGIN
    IF EXISTS (SELECT 1 FROM cloud_warehouse WHERE location_id = NEW.location_id) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'ISA互斥违规：该库存地点已登记为云仓，不能同时登记为门店';
    END IF;
END$$

CREATE TRIGGER trg_warehouse_bi_isa
BEFORE INSERT ON cloud_warehouse
FOR EACH ROW
BEGIN
    IF EXISTS (SELECT 1 FROM store WHERE location_id = NEW.location_id) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'ISA互斥违规：该库存地点已登记为门店，不能同时登记为云仓';
    END IF;
END$$

-- 3.2 会籍缴费校验：经办员工岗位必须为会籍业务员且归属该受理门店
CREATE TRIGGER trg_mpay_bi_check
BEFORE INSERT ON membership_payment
FOR EACH ROW
BEGIN
    DECLARE v_pos VARCHAR(30);
    DECLARE v_loc VARCHAR(16);
    SELECT position, location_id INTO v_pos, v_loc
    FROM employee WHERE employee_id = NEW.handler_id;

    IF v_pos <> '会籍业务员' OR v_loc <> NEW.store_id THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '会籍缴费违规：经办人必须是归属该受理门店的会籍业务员';
    END IF;
END$$

-- 3.3 会籍周期校验：关联缴费卡必须属于同一会员，且同一会员的会籍周期起止区间不得重叠
CREATE TRIGGER trg_mperiod_bi_check
BEFORE INSERT ON membership_period
FOR EACH ROW
BEGIN
    DECLARE v_card_member VARCHAR(16);

    SELECT mc.member_id INTO v_card_member
    FROM membership_payment AS mp
    JOIN member_card AS mc ON mc.card_no = mp.card_no
    WHERE mp.payment_no = NEW.payment_no;

    IF v_card_member IS NULL OR v_card_member <> NEW.member_id THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '会籍周期违规：缴费单关联的会员卡与开通周期的会员号不一致';
    END IF;

    IF EXISTS (
        SELECT 1 FROM membership_period
        WHERE member_id = NEW.member_id
          AND NEW.period_start <= period_end
          AND NEW.period_end >= period_start
    ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '会籍周期违规：同一会员的会籍有效周期区间不允许重叠';
    END IF;
END$$

-- 3.4 供货协议区间防重叠触发器（INSERT & UPDATE）：同一（供应商, SKU）的有效期不得交叉
CREATE TRIGGER trg_supply_agree_bi
BEFORE INSERT ON supply_agreement
FOR EACH ROW
BEGIN
    IF EXISTS (
        SELECT 1 FROM supply_agreement
        WHERE supplier_id = NEW.supplier_id
          AND sku_id = NEW.sku_id
          AND NEW.effective_date <= COALESCE(termination_date, '9999-12-31')
          AND COALESCE(NEW.termination_date, '9999-12-31') >= effective_date
    ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '供货协议违规：同一供应商对同一SKU的供货协议有效期区间重叠';
    END IF;
END$$

CREATE TRIGGER trg_supply_agree_bu
BEFORE UPDATE ON supply_agreement
FOR EACH ROW
BEGIN
    IF EXISTS (
        SELECT 1 FROM supply_agreement
        WHERE supplier_id = NEW.supplier_id
          AND sku_id = NEW.sku_id
          AND NOT (effective_date = OLD.effective_date)
          AND NEW.effective_date <= COALESCE(termination_date, '9999-12-31')
          AND COALESCE(NEW.termination_date, '9999-12-31') >= effective_date
    ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '供货协议更新违规：更新后的协议有效期与既有协议重叠';
    END IF;
END$$

-- 3.5 采购单创建校验（F19）：采购员岗位核验 + 供应商已准入 + 下单日存在审核通过且未过期的资质
CREATE TRIGGER trg_po_bi_check
BEFORE INSERT ON purchase_order
FOR EACH ROW
BEGIN
    DECLARE v_pos    VARCHAR(30);
    DECLARE v_status VARCHAR(20);

    SELECT position INTO v_pos FROM employee WHERE employee_id = NEW.purchaser_id;
    IF v_pos <> '采购员' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '采购权限违规：下单经办人岗位必须为采购员';
    END IF;

    SELECT admission_status INTO v_status FROM supplier WHERE supplier_id = NEW.supplier_id;
    IF v_status <> '已准入' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '供应商准入违规：仅允许向“已准入”供应商下达采购单';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM supplier_qualification
        WHERE supplier_id = NEW.supplier_id
          AND review_result = '审核通过'
          AND valid_until >= DATE(NEW.ordered_at)
    ) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '供应商资质违规：该供应商无有效期内且审核通过的资质证件';
    END IF;
END$$

-- 3.6 采购明细校验：下单日该供应商与该 SKU 必须存在有效供货协议，且目标地点温层兼容该 SKU
CREATE TRIGGER trg_poi_bi_check
BEFORE INSERT ON purchase_order_item
FOR EACH ROW
BEGIN
    DECLARE v_sup_id   VARCHAR(16);
    DECLARE v_loc_id   VARCHAR(16);
    DECLARE v_ord_date DATE;
    DECLARE v_loc_cond VARCHAR(30);
    DECLARE v_sku_cond VARCHAR(20);

    SELECT supplier_id, target_location_id, DATE(ordered_at)
    INTO v_sup_id, v_loc_id, v_ord_date
    FROM purchase_order WHERE po_no = NEW.po_no;

    IF NOT EXISTS (
        SELECT 1 FROM supply_agreement
        WHERE supplier_id = v_sup_id
          AND sku_id = NEW.sku_id
          AND v_ord_date BETWEEN effective_date AND COALESCE(termination_date, '9999-12-31')
    ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '采购明细违规：下单日期不存在该供应商对该SKU的有效供货协议';
    END IF;

    SELECT storage_condition INTO v_loc_cond FROM inventory_location WHERE location_id = v_loc_id;
    SELECT storage_condition INTO v_sku_cond FROM product_sku WHERE sku_id = NEW.sku_id;
    IF fn_storage_compatible(v_loc_cond, v_sku_cond) = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '采购明细违规：目标收货地点的存储条件无法满足该商品的温层要求';
    END IF;
END$$

-- 3.7 实收明细校验（C05 / R09 / 3.5）：
--     ① 核销采购行必须隶属本验收单关联的同一张采购单；
--     ② 若行验收结果为“合格”：实收地点必须等于采购单目标地点、实测存储条件必须匹配 SKU 标准存储条件、
--        建档批次 SKU 必须等于采购行 SKU、累计合格实收量不得超过采购数量！
CREATE TRIGGER trg_gri_bi_check
BEFORE INSERT ON goods_receipt_item
FOR EACH ROW
BEGIN
    DECLARE v_gr_po       VARCHAR(24);
    DECLARE v_gr_loc      VARCHAR(16);
    DECLARE v_gr_emp      VARCHAR(16);
    DECLARE v_emp_pos     VARCHAR(30);
    DECLARE v_poi_po      VARCHAR(24);
    DECLARE v_poi_sku     VARCHAR(16);
    DECLARE v_poi_qty     INT;
    DECLARE v_po_loc      VARCHAR(16);
    DECLARE v_sku_cond    VARCHAR(20);
    DECLARE v_batch_sku   VARCHAR(16);
    DECLARE v_already_rcv INT DEFAULT 0;

    SELECT po_no, received_location_id, inspector_id
    INTO v_gr_po, v_gr_loc, v_gr_emp
    FROM goods_receipt WHERE receipt_no = NEW.receipt_no;

    SELECT position INTO v_emp_pos FROM employee WHERE employee_id = v_gr_emp;
    IF v_emp_pos <> '收货验收员' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '验收权限违规：验收单经办人岗位必须为收货验收员';
    END IF;

    SELECT poi.po_no, poi.sku_id, poi.order_qty, po.target_location_id
    INTO v_poi_po, v_poi_sku, v_poi_qty, v_po_loc
    FROM purchase_order_item AS poi
    JOIN purchase_order AS po ON po.po_no = poi.po_no
    WHERE poi.po_item_id = NEW.po_item_id;

    IF v_gr_po <> v_poi_po THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '实收明细违规：核销的采购行不属于本验收单对应的采购单';
    END IF;

    IF NEW.line_result = '合格' THEN
        IF v_gr_loc <> v_po_loc THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '实收明细违规：到货地点与采购单目标收货地点不符，禁止作为合格品入账';
        END IF;

        SELECT storage_condition INTO v_sku_cond FROM product_sku WHERE sku_id = v_poi_sku;
        IF NEW.measured_storage_condition <> v_sku_cond THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '实收明细违规：现场实测存储条件与商品标准温层不符，必须拒收';
        END IF;

        SELECT sku_id INTO v_batch_sku FROM product_batch WHERE batch_no = NEW.created_batch_no;
        IF v_batch_sku <> v_poi_sku THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '实收明细违规：建档批次的SKU与采购明细SKU不一致';
        END IF;

        SELECT COALESCE(SUM(received_qty), 0) INTO v_already_rcv
        FROM goods_receipt_item
        WHERE po_item_id = NEW.po_item_id
          AND line_result = '合格';

        IF (v_already_rcv + NEW.received_qty) > v_poi_qty THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '采购超收违规（C05）：同一采购明细累计合格实收数量不得超过采购数量';
        END IF;
    END IF;
END$$

-- 3.8 销售订单创建校验（R01 / R04 / R05 / 3.5）：
--     ① 履约地点类型与渠道字段对齐：门店单 -> 必须位于 store 表、收银员归属该门店、会员卡下单日有效；
--     ② 线上单 -> 必须位于 cloud_warehouse 表、（云仓, 配送区域）必须存在于 warehouse_coverage 表、
--        若使用会员卡则下单日会员卡必须有效。
CREATE TRIGGER trg_sales_order_bi
BEFORE INSERT ON sales_order
FOR EACH ROW
BEGIN
    DECLARE v_loc_type VARCHAR(10);
    DECLARE v_emp_pos  VARCHAR(30);
    DECLARE v_emp_loc  VARCHAR(16);

    SET v_loc_type = fn_location_type(NEW.fulfill_location_id);

    IF v_loc_type = '门店' THEN
        IF NEW.zone_id IS NOT NULL OR NEW.cashier_id IS NULL OR NEW.card_no IS NULL THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '门店订单违规：线下门店订单必须持会员卡、填写收银工号，且不填配送区域';
        END IF;

        SELECT position, location_id INTO v_emp_pos, v_emp_loc
        FROM employee WHERE employee_id = NEW.cashier_id;
        IF v_emp_pos <> '门店收银员' OR v_emp_loc <> NEW.fulfill_location_id THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '门店订单违规：收银工号必须为归属本门店的门店收银员';
        END IF;

        IF fn_is_card_valid(NEW.card_no, DATE(NEW.ordered_at)) = 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '验卡失败（R01）：会员卡状态异常或会籍已过期，请先至会籍台续费';
        END IF;

    ELSEIF v_loc_type = '云仓' THEN
        IF NEW.zone_id IS NULL OR NEW.address_snapshot IS NULL OR NEW.cashier_id IS NOT NULL THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '线上订单违规：云仓履约订单必须填写配送区域与收货地址快照，且无收银工号';
        END IF;

        IF NOT EXISTS (
            SELECT 1 FROM warehouse_coverage
            WHERE warehouse_id = NEW.fulfill_location_id
              AND zone_id = NEW.zone_id
        ) THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '选仓覆盖违规（R05）：所选履约云仓未覆盖该配送区域（地址超区）';
        END IF;

        IF NEW.card_no IS NOT NULL AND fn_is_card_valid(NEW.card_no, DATE(NEW.ordered_at)) = 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '线上验卡失败（R04）：所选会员卡无效或会籍已过期';
        END IF;
    ELSE
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '销售订单违规：履约地点未登记为有效门店或云仓';
    END IF;
END$$

-- 3.9 销售订单状态机流转校验（C07 / R07）：严禁已出库订单取消、严禁非法逆向跳转
CREATE TRIGGER trg_sales_order_bu
BEFORE UPDATE ON sales_order
FOR EACH ROW
BEGIN
    IF OLD.order_status <> NEW.order_status THEN
        IF NOT (
            (OLD.order_status = '待支付' AND NEW.order_status IN ('已支付', '已取消'))
            OR (OLD.order_status = '已支付' AND NEW.order_status IN ('已出库', '已完成', '已取消'))
            OR (OLD.order_status = '已出库' AND NEW.order_status = '已完成')
            OR (OLD.order_status = '已完成' AND NEW.order_status = '退货中')
            OR (OLD.order_status = '退货中' AND NEW.order_status IN ('已退货', '已完成'))
        ) THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '订单状态机违规（C07/R07）：不允许的订单状态流转（如已出库订单不可直接取消）';
        END IF;
    END IF;
END$$

-- 3.10 订单明细商品合规性校验（表 1-3 渠道差异 / R04 / R05）：
--      线上单禁止购买“不可线上销售”SKU；非会员禁止购买“仅会员可购”SKU；履约地点温层必须兼容该 SKU
CREATE TRIGGER trg_soi_bi_check
BEFORE INSERT ON sales_order_item
FOR EACH ROW
BEGIN
    DECLARE v_loc_id     VARCHAR(16);
    DECLARE v_card_no    VARCHAR(20);
    DECLARE v_loc_type   VARCHAR(10);
    DECLARE v_loc_cond   VARCHAR(30);
    DECLARE v_sku_cond   VARCHAR(20);
    DECLARE v_online_ok  TINYINT(1);
    DECLARE v_mem_only   TINYINT(1);

    SELECT fulfill_location_id, card_no INTO v_loc_id, v_card_no
    FROM sales_order WHERE order_no = NEW.order_no;

    SET v_loc_type = fn_location_type(v_loc_id);
    SELECT storage_condition INTO v_loc_cond FROM inventory_location WHERE location_id = v_loc_id;
    SELECT storage_condition, online_saleable, member_only
    INTO v_sku_cond, v_online_ok, v_mem_only
    FROM product_sku WHERE sku_id = NEW.sku_id;

    IF v_loc_type = '云仓' AND v_online_ok = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '商品渠道限制：该SKU仅限线下门店销售，不支持线上下单';
    END IF;

    IF v_card_no IS NULL AND v_mem_only = 1 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '会员专享限制（R04）：该SKU仅限有效会员购买，非会员不可下单';
    END IF;

    IF fn_storage_compatible(v_loc_cond, v_sku_cond) = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '温层不匹配（R05）：履约地点的存储条件不支持该商品的温层要求';
    END IF;
END$$

-- 3.11 配送单校验（3.5节）：仅允许关联线上（云仓履约）销售订单
CREATE TRIGGER trg_delivery_bi_check
BEFORE INSERT ON delivery_order
FOR EACH ROW
BEGIN
    DECLARE v_loc_id VARCHAR(16);
    SELECT fulfill_location_id INTO v_loc_id FROM sales_order WHERE order_no = NEW.order_no;
    IF fn_location_type(v_loc_id) <> '云仓' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '配送单违规：线下门店自提订单不允许生成配送单';
    END IF;
END$$

-- 3.12 库存预占校验（C01 / C06 / 3.5）：
--      仅线上订单可预占；库存项地点必须等于订单履约云仓；批次 SKU 必须等于订单行 SKU；
--      批次状态可售且未过期；加上本次预占后“有效预占总量 <= 实物在库量”！
CREATE TRIGGER trg_res_bi_check
BEFORE INSERT ON stock_reservation
FOR EACH ROW
BEGIN
    DECLARE v_ord_loc    VARCHAR(16);
    DECLARE v_ord_date   DATE;
    DECLARE v_line_sku   VARCHAR(16);
    DECLARE v_bi_loc     VARCHAR(16);
    DECLARE v_bi_onhand  INT;
    DECLARE v_bi_status  VARCHAR(20);
    DECLARE v_batch_sku  VARCHAR(16);
    DECLARE v_expiry     DATE;
    DECLARE v_cur_res    INT DEFAULT 0;

    SELECT so.fulfill_location_id, DATE(so.ordered_at), soi.sku_id
    INTO v_ord_loc, v_ord_date, v_line_sku
    FROM sales_order AS so
    JOIN sales_order_item AS soi ON soi.order_no = so.order_no
    WHERE soi.order_no = NEW.order_no AND soi.line_no = NEW.line_no;

    IF fn_location_type(v_ord_loc) <> '云仓' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '库存预占违规：仅云仓履约的线上订单允许创建库存预占';
    END IF;

    SELECT bi.location_id, bi.on_hand_qty, bi.batch_status, pb.sku_id, pb.expiry_date
    INTO v_bi_loc, v_bi_onhand, v_bi_status, v_batch_sku, v_expiry
    FROM batch_inventory AS bi
    JOIN product_batch AS pb ON pb.batch_no = bi.batch_no
    WHERE bi.stock_item_id = NEW.stock_item_id;

    IF v_bi_loc <> v_ord_loc OR v_batch_sku <> v_line_sku THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '库存预占违规：预占库存项的地点或SKU与订单明细不一致';
    END IF;

    IF v_bi_status NOT IN ('正常可售', '临期预警') OR v_expiry < v_ord_date THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '库存预占违规：目标批次已冻结或已过期，不可预占';
    END IF;

    IF NEW.reservation_status = '有效' THEN
        SELECT COALESCE(SUM(reserved_qty), 0) INTO v_cur_res
        FROM stock_reservation
        WHERE stock_item_id = NEW.stock_item_id
          AND reservation_status = '有效';

        IF (v_cur_res + NEW.reserved_qty) > v_bi_onhand THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '库存不足（C01）：该批次有效预占总量不能超过实物在库量';
        END IF;
    END IF;
END$$

-- 3.13 库存预占状态流转校验：仅允许从“有效”单向转为“已释放”或“已扣减”，禁止逆向复活
CREATE TRIGGER trg_res_bu_check
BEFORE UPDATE ON stock_reservation
FOR EACH ROW
BEGIN
    IF OLD.reservation_status <> NEW.reservation_status THEN
        IF NOT (OLD.reservation_status = '有效' AND NEW.reservation_status IN ('已释放', '已扣减')) THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '预占状态机违规（R06）：已释放或已扣减的预占记录不可恢复或二次流转';
        END IF;
    END IF;
END$$

-- 3.14 实际销售批次校验（C02 / R03 / 3.5）：
--      库存项地点必须等于订单履约地点；批次 SKU 必须等于订单行 SKU；同一订单行累计分摊售出量 <= 订单行购买量
CREATE TRIGGER trg_sba_bi_check
BEFORE INSERT ON sales_batch_allocation
FOR EACH ROW
BEGIN
    DECLARE v_ord_loc   VARCHAR(16);
    DECLARE v_line_sku  VARCHAR(16);
    DECLARE v_line_qty  INT;
    DECLARE v_bi_loc    VARCHAR(16);
    DECLARE v_batch_sku VARCHAR(16);
    DECLARE v_cur_sold  INT DEFAULT 0;

    SELECT so.fulfill_location_id, soi.sku_id, soi.quantity
    INTO v_ord_loc, v_line_sku, v_line_qty
    FROM sales_order AS so
    JOIN sales_order_item AS soi ON soi.order_no = so.order_no
    WHERE soi.order_no = NEW.order_no AND soi.line_no = NEW.line_no;

    SELECT bi.location_id, pb.sku_id
    INTO v_bi_loc, v_batch_sku
    FROM batch_inventory AS bi
    JOIN product_batch AS pb ON pb.batch_no = bi.batch_no
    WHERE bi.stock_item_id = NEW.stock_item_id;

    IF v_bi_loc <> v_ord_loc OR v_batch_sku <> v_line_sku THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '销售批次违规：出货库存项的地点或SKU与订单明细不一致';
    END IF;

    SELECT COALESCE(SUM(sold_qty), 0) INTO v_cur_sold
    FROM sales_batch_allocation
    WHERE order_no = NEW.order_no AND line_no = NEW.line_no;

    IF (v_cur_sold + NEW.sold_qty) > v_line_qty THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '销售批次超量违规（C02）：订单行分摊批次售出数量之和超过该行购买数量';
    END IF;
END$$

-- 3.15 批次库存更新保护（C01）：更新后的实物在库量必须 >= 当前有效预占总量（防盘亏/出库击穿已预占库存）
CREATE TRIGGER trg_bi_bu_check
BEFORE UPDATE ON batch_inventory
FOR EACH ROW
BEGIN
    DECLARE v_active_res INT DEFAULT 0;
    IF NEW.on_hand_qty < 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '库存余额违规（C01）：实物在库量不能为负数';
    END IF;

    SELECT COALESCE(SUM(reserved_qty), 0) INTO v_active_res
    FROM stock_reservation
    WHERE stock_item_id = NEW.stock_item_id
      AND reservation_status = '有效';

    IF NEW.on_hand_qty < v_active_res THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '库存余额违规（C01）：扣减后实物在库量小于当前有效预占量，可售余额不能为负';
    END IF;
END$$

-- 3.16 库存流水记账联动触发器（加工 5.1 核心机制）：
--      每写入一条库存流水，自动将 change_qty 同步叠加至 batch_inventory.on_hand_qty，
--      从底层机制上保证“实物在库量 ≡ 全部流水变动量累计之和”（无 ERROR 1442，因修改的是另一张表）
CREATE TRIGGER trg_ledger_ai_sync_stock
AFTER INSERT ON stock_ledger
FOR EACH ROW
BEGIN
    UPDATE batch_inventory
    SET on_hand_qty = on_hand_qty + NEW.change_qty
    WHERE stock_item_id = NEW.stock_item_id;
END$$

-- 3.17 库存流水四张来源表【互斥 + 变动类型匹配 + 地点批次一致性】触发器组（3.5节）
-- (a) 销售记账来源
CREATE TRIGGER trg_lss_bi_mutex
BEFORE INSERT ON ledger_src_sale
FOR EACH ROW
BEGIN
    DECLARE v_type    VARCHAR(20);
    DECLARE v_item_id BIGINT;
    DECLARE v_bi_loc  VARCHAR(16);
    DECLARE v_ord_loc VARCHAR(16);

    IF EXISTS (SELECT 1 FROM ledger_src_receipt    WHERE ledger_id = NEW.ledger_id)
    OR EXISTS (SELECT 1 FROM ledger_src_return     WHERE ledger_id = NEW.ledger_id)
    OR EXISTS (SELECT 1 FROM ledger_src_adjustment WHERE ledger_id = NEW.ledger_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '流水溯源互斥违规：该流水号已登记在其他记账来源表中';
    END IF;

    SELECT change_type, stock_item_id INTO v_type, v_item_id
    FROM stock_ledger WHERE ledger_id = NEW.ledger_id;
    IF v_type <> '销售出库' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '流水类型不匹配：销售记账来源仅允许关联“销售出库”流水';
    END IF;

    SELECT location_id INTO v_bi_loc FROM batch_inventory WHERE stock_item_id = v_item_id;
    SELECT fulfill_location_id INTO v_ord_loc FROM sales_order WHERE order_no = NEW.order_no;
    IF v_bi_loc <> v_ord_loc THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '流水地点不一致：销售流水库存地点与订单履约地点不符';
    END IF;
END$$

-- (b) 收货记账来源
CREATE TRIGGER trg_lsrec_bi_mutex
BEFORE INSERT ON ledger_src_receipt
FOR EACH ROW
BEGIN
    DECLARE v_type       VARCHAR(20);
    DECLARE v_item_id    BIGINT;
    DECLARE v_bi_loc     VARCHAR(16);
    DECLARE v_bi_batch   VARCHAR(28);
    DECLARE v_gr_loc     VARCHAR(16);
    DECLARE v_gri_batch  VARCHAR(28);
    DECLARE v_gri_res    VARCHAR(20);

    IF EXISTS (SELECT 1 FROM ledger_src_sale       WHERE ledger_id = NEW.ledger_id)
    OR EXISTS (SELECT 1 FROM ledger_src_return     WHERE ledger_id = NEW.ledger_id)
    OR EXISTS (SELECT 1 FROM ledger_src_adjustment WHERE ledger_id = NEW.ledger_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '流水溯源互斥违规：该流水号已登记在其他记账来源表中';
    END IF;

    SELECT change_type, stock_item_id INTO v_type, v_item_id
    FROM stock_ledger WHERE ledger_id = NEW.ledger_id;
    IF v_type <> '收货入库' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '流水类型不匹配：收货记账来源仅允许关联“收货入库”流水';
    END IF;

    SELECT location_id, batch_no INTO v_bi_loc, v_bi_batch
    FROM batch_inventory WHERE stock_item_id = v_item_id;

    SELECT gr.received_location_id, gri.created_batch_no, gri.line_result
    INTO v_gr_loc, v_gri_batch, v_gri_res
    FROM goods_receipt_item AS gri
    JOIN goods_receipt AS gr ON gr.receipt_no = gri.receipt_no
    WHERE gri.receipt_no = NEW.receipt_no AND gri.line_no = NEW.line_no;

    IF v_gri_res <> '合格' OR v_bi_loc <> v_gr_loc OR v_bi_batch <> v_gri_batch THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '收货流水不一致：仅合格实收行可入库，且地点/批次须与实收明细一致';
    END IF;
END$$

-- (c) 退货记账来源（使用退货单接收地点 + 原销售批次）
CREATE TRIGGER trg_lsret_bi_mutex
BEFORE INSERT ON ledger_src_return
FOR EACH ROW
BEGIN
    DECLARE v_type       VARCHAR(20);
    DECLARE v_item_id    BIGINT;
    DECLARE v_bi_loc     VARCHAR(16);
    DECLARE v_bi_batch   VARCHAR(28);
    DECLARE v_ret_loc    VARCHAR(16);
    DECLARE v_orig_batch VARCHAR(28);

    IF EXISTS (SELECT 1 FROM ledger_src_sale       WHERE ledger_id = NEW.ledger_id)
    OR EXISTS (SELECT 1 FROM ledger_src_receipt    WHERE ledger_id = NEW.ledger_id)
    OR EXISTS (SELECT 1 FROM ledger_src_adjustment WHERE ledger_id = NEW.ledger_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '流水溯源互斥违规：该流水号已登记在其他记账来源表中';
    END IF;

    SELECT change_type, stock_item_id INTO v_type, v_item_id
    FROM stock_ledger WHERE ledger_id = NEW.ledger_id;
    IF v_type NOT IN ('退货入库', '退货报损') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '流水类型不匹配：退货记账来源仅允许关联“退货入库”或“退货报损”流水';
    END IF;

    SELECT location_id, batch_no INTO v_bi_loc, v_bi_batch
    FROM batch_inventory WHERE stock_item_id = v_item_id;

    SELECT ro.receive_location_id, orig_bi.batch_no
    INTO v_ret_loc, v_orig_batch
    FROM return_item AS ri
    JOIN return_order AS ro ON ro.return_no = ri.return_no
    JOIN sales_batch_allocation AS sba ON sba.allocation_id = ri.allocation_id
    JOIN batch_inventory AS orig_bi ON orig_bi.stock_item_id = sba.stock_item_id
    WHERE ri.return_item_id = NEW.return_item_id;

    IF v_bi_loc <> v_ret_loc OR v_bi_batch <> v_orig_batch THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '退货流水不一致：退货处置流水的地点须等于退货接收地点、批次须等于原销售批次';
    END IF;
END$$

-- (d) 调整记账来源
CREATE TRIGGER trg_lsadj_bi_mutex
BEFORE INSERT ON ledger_src_adjustment
FOR EACH ROW
BEGIN
    DECLARE v_type    VARCHAR(20);
    DECLARE v_item_id BIGINT;
    DECLARE v_bi_loc  VARCHAR(16);
    DECLARE v_adj_loc VARCHAR(16);

    IF EXISTS (SELECT 1 FROM ledger_src_sale    WHERE ledger_id = NEW.ledger_id)
    OR EXISTS (SELECT 1 FROM ledger_src_receipt WHERE ledger_id = NEW.ledger_id)
    OR EXISTS (SELECT 1 FROM ledger_src_return  WHERE ledger_id = NEW.ledger_id) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '流水溯源互斥违规：该流水号已登记在其他记账来源表中';
    END IF;

    SELECT change_type, stock_item_id INTO v_type, v_item_id
    FROM stock_ledger WHERE ledger_id = NEW.ledger_id;
    IF v_type NOT IN ('盘盈', '盘亏', '报损') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '流水类型不匹配：调整记账来源仅允许关联“盘盈/盘亏/报损”流水';
    END IF;

    SELECT location_id INTO v_bi_loc FROM batch_inventory WHERE stock_item_id = v_item_id;
    SELECT location_id INTO v_adj_loc FROM stock_adjustment WHERE adjustment_no = NEW.adjustment_no;
    IF v_bi_loc <> v_adj_loc THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '调整流水不一致：流水库存地点须与库存调整单地点一致';
    END IF;
END$$

-- 3.18 退货明细限额与原订单一致性校验（C03 / R10 / 3.5）：
--      ① 退货明细指向的销售分摊号必须隶属于退货单头所指的同一张原销售订单；
--      ② 同一实际销售批次的累计退货量（含未完结申请）严禁超过原售出数量！
CREATE TRIGGER trg_ri_bi_check
BEFORE INSERT ON return_item
FOR EACH ROW
BEGIN
    DECLARE v_ro_order   VARCHAR(24);
    DECLARE v_sba_order  VARCHAR(24);
    DECLARE v_returnable INT;

    SELECT order_no INTO v_ro_order FROM return_order WHERE return_no = NEW.return_no;
    SELECT order_no INTO v_sba_order FROM sales_batch_allocation WHERE allocation_id = NEW.allocation_id;

    IF v_ro_order <> v_sba_order THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '退货明细违规：引用的实际销售批次分摊不属于本退货单关联的原销售订单';
    END IF;

    SET v_returnable = fn_returnable_qty(NEW.allocation_id);
    IF NEW.requested_qty > v_returnable THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '退货超量违规（C03/R10）：申请退货数量超过该销售批次剩余可退数量';
    END IF;
END$$

CREATE TRIGGER trg_ri_bu_check
BEFORE UPDATE ON return_item
FOR EACH ROW
BEGIN
    DECLARE v_sold       INT;
    DECLARE v_other_appr INT DEFAULT 0;

    IF NEW.approved_qty IS NOT NULL THEN
        SELECT sold_qty INTO v_sold
        FROM sales_batch_allocation WHERE allocation_id = NEW.allocation_id;

        SELECT COALESCE(SUM(COALESCE(ri.approved_qty, ri.requested_qty)), 0)
        INTO v_other_appr
        FROM return_item AS ri
        JOIN return_order AS ro ON ro.return_no = ri.return_no
        WHERE ri.allocation_id = NEW.allocation_id
          AND ri.return_item_id <> OLD.return_item_id
          AND ro.return_status <> '已驳回';

        IF (v_other_appr + NEW.approved_qty) > v_sold THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = '退货核准超量违规（C03）：同一实际销售批次累计核准退货量超过原售出数量';
        END IF;
    END IF;
END$$

-- 3.19 退款记录多重限额与岗位权限校验（C04 / R14 / 3.5）：
--      ① 经办人岗位必须为“售后专员”；
--      ② 原支付流水必须属于该退货单对应的同一原订单且状态为“支付成功”；
--      ③ 同一原支付流水的累计退款 <= 该笔原支付金额；订单累计退款 <= 原订单实付总额！
CREATE TRIGGER trg_rf_bi_check
BEFORE INSERT ON refund_record
FOR EACH ROW
BEGIN
    DECLARE v_emp_pos      VARCHAR(30);
    DECLARE v_ro_order     VARCHAR(24);
    DECLARE v_ro_status    VARCHAR(20);
    DECLARE v_pay_order    VARCHAR(24);
    DECLARE v_pay_status   VARCHAR(20);
    DECLARE v_pay_amt      DECIMAL(12,2);
    DECLARE v_pay_refunded DECIMAL(12,2) DEFAULT 0.00;
    DECLARE v_ord_paid     DECIMAL(12,2) DEFAULT 0.00;
    DECLARE v_ord_refunded DECIMAL(12,2) DEFAULT 0.00;

    SELECT position INTO v_emp_pos FROM employee WHERE employee_id = NEW.refund_operator_id;
    IF v_emp_pos <> '售后专员' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '退款权限违规：退款操作仅限“售后专员”岗位执行';
    END IF;

    SELECT order_no, return_status INTO v_ro_order, v_ro_status
    FROM return_order WHERE return_no = NEW.return_no;

    IF v_ro_status NOT IN ('待退款', '已结算') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '退款流程违规（R11/R13）：退货单尚未完成审核/签收质检，禁止提前退款';
    END IF;

    SELECT order_no, payment_status, amount
    INTO v_pay_order, v_pay_status, v_pay_amt
    FROM payment_record WHERE payment_txn_no = NEW.payment_txn_no;

    IF v_ro_order <> v_pay_order OR v_pay_status <> '支付成功' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '原路退款违规（R14）：原支付流水不属于该退货单对应的原订单或未支付成功';
    END IF;

    SELECT COALESCE(SUM(amount), 0.00) INTO v_pay_refunded
    FROM refund_record
    WHERE payment_txn_no = NEW.payment_txn_no
      AND refund_status IN ('处理中', '退款成功');

    IF (v_pay_refunded + NEW.amount) > v_pay_amt THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '退款超限违规（3.5）：同一原支付记录的累计退款金额超过该笔支付金额';
    END IF;

    SET v_ord_paid = fn_order_paid_amount(v_ro_order);
    SELECT COALESCE(SUM(rr.amount), 0.00) INTO v_ord_refunded
    FROM refund_record AS rr
    JOIN return_order AS ro ON ro.return_no = rr.return_no
    WHERE ro.order_no = v_ro_order
      AND rr.refund_status IN ('处理中', '退款成功');

    IF (v_ord_refunded + NEW.amount) > v_ord_paid THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '订单退款超限违规（C04/R14）：订单累计退款金额不得超过原订单实付总额';
    END IF;
END$$

-- 3.20 退款分摊限额校验（C03 / 3.5）：
--      ① 退货行必须隶属本次退款对应的退货单；
--      ② 单笔退款的分摊累计 <= 该笔退款金额；
--      ③ 退货行累计分摊 <= 核准数量 × 成交单价；原订单行累计分摊 <= 订单行成交总额！
CREATE TRIGGER trg_ra_bi_check
BEFORE INSERT ON refund_allocation
FOR EACH ROW
BEGIN
    DECLARE v_rf_return      VARCHAR(24);
    DECLARE v_rf_amt         DECIMAL(12,2);
    DECLARE v_rf_alloc_sum   DECIMAL(12,2) DEFAULT 0.00;
    DECLARE v_ri_return      VARCHAR(24);
    DECLARE v_ri_appr_qty    INT;
    DECLARE v_ord_no         VARCHAR(24);
    DECLARE v_line_no        INT;
    DECLARE v_line_qty       INT;
    DECLARE v_deal_price     DECIMAL(10,2);
    DECLARE v_ri_alloc_sum   DECIMAL(12,2) DEFAULT 0.00;
    DECLARE v_line_alloc_sum DECIMAL(12,2) DEFAULT 0.00;

    SELECT return_no, amount INTO v_rf_return, v_rf_amt
    FROM refund_record WHERE refund_no = NEW.refund_no;

    SELECT ri.return_no, COALESCE(ri.approved_qty, 0), soi.order_no, soi.line_no, soi.quantity, soi.deal_price
    INTO v_ri_return, v_ri_appr_qty, v_ord_no, v_line_no, v_line_qty, v_deal_price
    FROM return_item AS ri
    JOIN sales_batch_allocation AS sba ON sba.allocation_id = ri.allocation_id
    JOIN sales_order_item AS soi ON soi.order_no = sba.order_no AND soi.line_no = sba.line_no
    WHERE ri.return_item_id = NEW.return_item_id;

    IF v_rf_return <> v_ri_return THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '退款分摊违规：被分摊的退货明细不属于本退款单关联的退货单';
    END IF;

    SELECT COALESCE(SUM(allocated_amount), 0.00) INTO v_rf_alloc_sum
    FROM refund_allocation WHERE refund_no = NEW.refund_no;
    IF (v_rf_alloc_sum + NEW.allocated_amount) > v_rf_amt THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '退款分摊违规：单笔退款的分摊明细之和不能超过该笔退款总金额';
    END IF;

    SELECT COALESCE(SUM(ra.allocated_amount), 0.00) INTO v_ri_alloc_sum
    FROM refund_allocation AS ra
    JOIN refund_record AS rr ON rr.refund_no = ra.refund_no
    WHERE ra.return_item_id = NEW.return_item_id
      AND rr.refund_status IN ('处理中', '退款成功');

    IF (v_ri_alloc_sum + NEW.allocated_amount) > (v_ri_appr_qty * v_deal_price) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '退货行退款超限：该退货明细累计退款分摊超过“核准退货量×原成交单价”';
    END IF;

    SELECT COALESCE(SUM(ra.allocated_amount), 0.00) INTO v_line_alloc_sum
    FROM refund_allocation AS ra
    JOIN refund_record AS rr ON rr.refund_no = ra.refund_no
    JOIN return_item AS ri ON ri.return_item_id = ra.return_item_id
    JOIN sales_batch_allocation AS sba ON sba.allocation_id = ri.allocation_id
    WHERE sba.order_no = v_ord_no
      AND sba.line_no = v_line_no
      AND rr.refund_status IN ('处理中', '退款成功');

    IF (v_line_alloc_sum + NEW.allocated_amount) > (v_line_qty * v_deal_price) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '订单行退款超限（C03）：同一订单明细累计退款金额不得超过该行原成交金额';
    END IF;
END$$

-- 3.21 已入账历史单据防物理删除触发器组（3.5节：保留完整审计与财务引用链）
CREATE TRIGGER trg_ledger_bd_forbid
BEFORE DELETE ON stock_ledger
FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '审计保护：已入账的库存流水严禁物理删除，请通过盘点/调整单冲正';
END$$

CREATE TRIGGER trg_pay_bd_forbid
BEFORE DELETE ON payment_record
FOR EACH ROW
BEGIN
    IF OLD.payment_status IN ('支付成功', '已撤销') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '审计保护：已入账的支付记录严禁物理删除';
    END IF;
END$$

CREATE TRIGGER trg_rf_bd_forbid
BEFORE DELETE ON refund_record
FOR EACH ROW
BEGIN
    IF OLD.refund_status = '退款成功' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '审计保护：已成功入账的退款记录严禁物理删除';
    END IF;
END$$

CREATE TRIGGER trg_mpay_bd_forbid
BEFORE DELETE ON membership_payment
FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '审计保护：历史会籍缴费记录严禁物理删除';
END$$

CREATE TRIGGER trg_so_bd_forbid
BEFORE DELETE ON sales_order
FOR EACH ROW
BEGIN
    IF OLD.order_status <> '待支付' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '审计保护：已生效/已入账的销售订单严禁物理删除';
    END IF;
END$$

DELIMITER ;


-- ============================================================================
-- Part 4. 存储过程（PROCEDURE，含事务 ACID 与并发锁控制）—— 对照 Lecture 6 & 10
-- 规范结构：
--   DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
--   START TRANSACTION; ... SELECT ... FOR UPDATE; ... COMMIT;
-- ============================================================================

DROP PROCEDURE IF EXISTS sp_open_membership;
DROP PROCEDURE IF EXISTS sp_renew_membership;
DROP PROCEDURE IF EXISTS sp_add_family_card;
DROP PROCEDURE IF EXISTS sp_store_checkout;
DROP PROCEDURE IF EXISTS sp_online_place_order;
DROP PROCEDURE IF EXISTS sp_online_pay;
DROP PROCEDURE IF EXISTS sp_online_pay_failed;
DROP PROCEDURE IF EXISTS sp_online_cancel_order;
DROP PROCEDURE IF EXISTS sp_online_pick_and_ship;
DROP PROCEDURE IF EXISTS sp_confirm_delivery;
DROP PROCEDURE IF EXISTS sp_generate_replenishment_alerts;
DROP PROCEDURE IF EXISTS sp_receive_goods;
DROP PROCEDURE IF EXISTS sp_apply_return;
DROP PROCEDURE IF EXISTS sp_review_return;
DROP PROCEDURE IF EXISTS sp_receive_return_qc;
DROP PROCEDURE IF EXISTS sp_store_inspect_return;
DROP PROCEDURE IF EXISTS sp_refund_return;
DROP PROCEDURE IF EXISTS sp_stock_adjustment;

DELIMITER $$

-- ----------------------------------------------------------------------------
-- 4.1 新办会员卡与首期会籍（F02）：同一事务写入 会员 + 主卡 + 缴费记录 + 会籍周期（1:1 强制参与）
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_open_membership(
    IN p_member_id       VARCHAR(16),
    IN p_member_name     VARCHAR(40),
    IN p_phone           VARCHAR(20),
    IN p_card_no         VARCHAR(20),
    IN p_store_id        VARCHAR(16),
    IN p_handler_id      VARCHAR(16),
    IN p_membership_type VARCHAR(20), -- '普通会籍' 或 '卓越会籍'
    IN p_payment_no      VARCHAR(24),
    IN p_amount          DECIMAL(10,2),
    IN p_paid_at         DATETIME
)
BEGIN
    DECLARE v_now        DATETIME;
    DECLARE v_start_date DATE;
    DECLARE v_end_date   DATE;
    DECLARE v_pay_type   VARCHAR(20);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_now = COALESCE(p_paid_at, NOW());
    SET v_start_date = DATE(v_now);
    SET v_end_date = DATE_SUB(DATE_ADD(v_start_date, INTERVAL 1 YEAR), INTERVAL 1 DAY);
    SET v_pay_type = IF(p_membership_type = '卓越会籍', '新办卓越会籍', '新办普通会籍');

    START TRANSACTION;

    INSERT INTO member (member_id, member_name, phone, register_channel, membership_status)
    VALUES (p_member_id, p_member_name, p_phone, '门店现场', '有效');

    INSERT INTO member_card (
        card_no, member_id, card_type, holder_name,
        relation_to_primary, holder_phone, card_status, activation_status
    ) VALUES (
        p_card_no, p_member_id, '主卡', p_member_name,
        '本人', p_phone, '正常', '已激活'
    );

    INSERT INTO membership_payment (
        payment_no, card_no, store_id, handler_id, payment_type, amount, paid_at
    ) VALUES (
        p_payment_no, p_card_no, p_store_id, p_handler_id, v_pay_type, p_amount, v_now
    );

    INSERT INTO membership_period (
        member_id, period_start, period_end, membership_type, payment_no
    ) VALUES (
        p_member_id, v_start_date, v_end_date, p_membership_type, p_payment_no
    );

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.2 会籍续费（F02）：锁定会员行，自动衔接最新周期（未过期顺延1年，已过期从续费日起算1年）
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_renew_membership(
    IN p_card_no         VARCHAR(20),
    IN p_store_id        VARCHAR(16),
    IN p_handler_id      VARCHAR(16),
    IN p_membership_type VARCHAR(20),
    IN p_payment_no      VARCHAR(24),
    IN p_amount          DECIMAL(10,2),
    IN p_paid_at         DATETIME
)
BEGIN
    DECLARE v_member_id  VARCHAR(16);
    DECLARE v_max_end    DATE;
    DECLARE v_now        DATETIME;
    DECLARE v_start_date DATE;
    DECLARE v_end_date   DATE;
    DECLARE v_pay_type   VARCHAR(20);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_now = COALESCE(p_paid_at, NOW());
    SET v_pay_type = IF(p_membership_type = '卓越会籍', '续费卓越会籍', '续费普通会籍');

    START TRANSACTION;

    SELECT m.member_id INTO v_member_id
    FROM member_card AS mc
    JOIN member AS m ON m.member_id = mc.member_id
    WHERE mc.card_no = p_card_no
    FOR UPDATE;

    IF v_member_id IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '续费失败：会员卡号不存在';
    END IF;

    SELECT MAX(period_end) INTO v_max_end
    FROM membership_period
    WHERE member_id = v_member_id
    FOR UPDATE;

    IF v_max_end IS NOT NULL AND v_max_end >= DATE(v_now) THEN
        SET v_start_date = DATE_ADD(v_max_end, INTERVAL 1 DAY);
    ELSE
        SET v_start_date = DATE(v_now);
    END IF;
    SET v_end_date = DATE_SUB(DATE_ADD(v_start_date, INTERVAL 1 YEAR), INTERVAL 1 DAY);

    UPDATE member
    SET membership_status = '有效'
    WHERE member_id = v_member_id;

    INSERT INTO membership_payment (
        payment_no, card_no, store_id, handler_id, payment_type, amount, paid_at
    ) VALUES (
        p_payment_no, p_card_no, p_store_id, p_handler_id, v_pay_type, p_amount, v_now
    );

    INSERT INTO membership_period (
        member_id, period_start, period_end, membership_type, payment_no
    ) VALUES (
        v_member_id, v_start_date, v_end_date, p_membership_type, p_payment_no
    );

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.3 绑定并激活亲友卡（1.2.2 会籍管理）
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_add_family_card(
    IN p_primary_card_no VARCHAR(20),
    IN p_family_card_no  VARCHAR(20),
    IN p_holder_name     VARCHAR(40),
    IN p_relation        VARCHAR(20),
    IN p_holder_phone    VARCHAR(20)
)
BEGIN
    DECLARE v_member_id VARCHAR(16);
    DECLARE v_card_type VARCHAR(20);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT member_id, card_type INTO v_member_id, v_card_type
    FROM member_card
    WHERE card_no = p_primary_card_no
    FOR UPDATE;

    IF v_member_id IS NULL OR v_card_type <> '主卡' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '亲友卡绑定失败：必须提供有效的主卡卡号';
    END IF;

    INSERT INTO member_card (
        card_no, member_id, card_type, holder_name,
        relation_to_primary, holder_phone, card_status, activation_status
    ) VALUES (
        p_family_card_no, v_member_id, '亲友卡', p_holder_name,
        p_relation, p_holder_phone, '正常', '已激活'
    );

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.4 线下门店收银结账（F01, F03-F06 / R01-R03 / C02）：
--     入参 p_items_json 示例：
--     '[{"line_no":1,"sku_id":"SKU00001","qty":2,"batches":[{"batch_no":"B...","sold_qty":1},{"batch_no":"B...","sold_qty":1}]}]'
--     同事务完成：验卡 -> 订单头 -> 订单行(取会员价快照) -> 支付记录 -> 实际销售批次(核对C02合计相等)
--                -> 锁批次库存 -> 写销售出库流水(触发器自动扣减on_hand_qty) -> 写销售记账来源！
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_store_checkout(
    IN p_order_no       VARCHAR(24),
    IN p_store_id       VARCHAR(16),
    IN p_card_no        VARCHAR(20),
    IN p_cashier_id     VARCHAR(16),
    IN p_payment_txn_no VARCHAR(28),
    IN p_payment_method VARCHAR(20),
    IN p_items_json     JSON,
    IN p_ordered_at     DATETIME
)
BEGIN
    DECLARE v_now          DATETIME;
    DECLARE v_total_amount DECIMAL(12,2) DEFAULT 0.00;
    DECLARE v_mismatch_cnt INT DEFAULT 0;
    DECLARE v_done         INT DEFAULT 0;
    DECLARE v_stock_id     BIGINT;
    DECLARE v_sold_qty     INT;
    DECLARE v_ledger_id    BIGINT;

    DECLARE cur_alloc CURSOR FOR
        SELECT sba.stock_item_id, sba.sold_qty
        FROM sales_batch_allocation AS sba
        WHERE sba.order_no = p_order_no
        ORDER BY sba.stock_item_id;

    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_now = COALESCE(p_ordered_at, NOW());

    IF JSON_LENGTH(p_items_json) IS NULL OR JSON_LENGTH(p_items_json) = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '门店结账失败：订单商品明细不能为空';
    END IF;

    START TRANSACTION;

    -- 1) 创建销售订单头（触发器 trg_sales_order_bi 自动校验门店、收银员岗位与 fn_is_card_valid 验卡）
    INSERT INTO sales_order (
        order_no, card_no, buyer_id, fulfill_location_id, zone_id,
        cashier_id, ordered_at, shipping_fee, address_snapshot, order_status
    ) VALUES (
        p_order_no, p_card_no, NULL, p_store_id, NULL,
        p_cashier_id, v_now, 0.00, NULL, '已完成'
    );

    -- 2) 插入订单明细（按 SKU 当前会员价写入成交单价快照）
    INSERT INTO sales_order_item (order_no, line_no, sku_id, quantity, deal_price)
    SELECT
        p_order_no,
        jt.line_no,
        jt.sku_id,
        jt.qty,
        ps.member_price
    FROM JSON_TABLE(
        p_items_json, '$[*]'
        COLUMNS (
            line_no INT         PATH '$.line_no',
            sku_id  VARCHAR(16) PATH '$.sku_id',
            qty     INT         PATH '$.qty'
        )
    ) AS jt
    JOIN product_sku AS ps ON ps.sku_id = jt.sku_id;

    -- 3) 锁定涉及的批次库存行并写入实际销售批次分摊
    SELECT COUNT(*) INTO v_mismatch_cnt
    FROM batch_inventory AS bi
    WHERE bi.location_id = p_store_id
      AND bi.batch_no IN (
          SELECT jb.batch_no
          FROM JSON_TABLE(
              p_items_json, '$[*].batches[*]'
              COLUMNS (batch_no VARCHAR(28) PATH '$.batch_no')
          ) AS jb
      )
    FOR UPDATE;

    INSERT INTO sales_batch_allocation (order_no, line_no, stock_item_id, sold_qty)
    SELECT
        p_order_no,
        jt.line_no,
        bi.stock_item_id,
        jt.sold_qty
    FROM JSON_TABLE(
        p_items_json, '$[*]'
        COLUMNS (
            line_no INT PATH '$.line_no',
            NESTED PATH '$.batches[*]' COLUMNS (
                batch_no VARCHAR(28) PATH '$.batch_no',
                sold_qty INT         PATH '$.sold_qty'
            )
        )
    ) AS jt
    JOIN batch_inventory AS bi
      ON bi.location_id = p_store_id AND bi.batch_no = jt.batch_no;

    -- 4) 核验规则 R03 / C02：每一条订单明细的销售批次数量合计必须严格等于该明细数量
    SELECT COUNT(*) INTO v_mismatch_cnt
    FROM sales_order_item AS soi
    LEFT JOIN (
        SELECT order_no, line_no, SUM(sold_qty) AS sum_sold
        FROM sales_batch_allocation
        WHERE order_no = p_order_no
        GROUP BY order_no, line_no
    ) AS alloc ON alloc.order_no = soi.order_no AND alloc.line_no = soi.line_no
    WHERE soi.order_no = p_order_no
      AND soi.quantity <> COALESCE(alloc.sum_sold, 0);

    IF v_mismatch_cnt > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '门店结账失败（R03/C02）：存在订单明细的实际销售批次数量之和不等于购买数量';
    END IF;

    -- 5) 写入成功支付记录
    SELECT SUM(quantity * deal_price) INTO v_total_amount
    FROM sales_order_item WHERE order_no = p_order_no;

    INSERT INTO payment_record (
        payment_txn_no, order_no, payment_method, amount, paid_at, payment_status
    ) VALUES (
        p_payment_txn_no, p_order_no, p_payment_method, v_total_amount, v_now, '支付成功'
    );

    -- 6) 逐批次写入“销售出库”库存流水（触发器自动扣减 on_hand_qty）及“销售记账来源”（成对落库）
    SET v_done = 0;
    OPEN cur_alloc;
    read_loop: LOOP
        FETCH cur_alloc INTO v_stock_id, v_sold_qty;
        IF v_done = 1 THEN
            LEAVE read_loop;
        END IF;

        INSERT INTO stock_ledger (stock_item_id, change_type, change_qty, occurred_at)
        VALUES (v_stock_id, '销售出库', -v_sold_qty, v_now);

        SET v_ledger_id = LAST_INSERT_ID();

        INSERT INTO ledger_src_sale (ledger_id, order_no)
        VALUES (v_ledger_id, p_order_no);
    END LOOP;
    CLOSE cur_alloc;

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.5 线上自动选仓下单与 FEFO 库存预占（F08-F12 / R04-R06 / 并发控制核心过程）：
--     入参 p_items_json 示例：'[{"line_no":1,"sku_id":"SKU00001","qty":3}]'
--     核心并发机制：
--       1) 识别会员/非会员，确定适用价（会员价/非会员价）与免运门槛（会员满99免运，否则15元；非会员固定15元）；
--       2) 在覆盖 p_zone_id 的候选云仓中，筛选存储条件兼容全部商品、且单仓总可售量能整单备齐的云仓；
--       3) 对选定云仓下涉及 SKU 的全部批次库存执行 SELECT ... FOR UPDATE 排他行锁（防止并发超卖“抢最后一件”）；
--       4) 加锁后二次复核可售余额，按 FEFO（expiry_date 升序）游标逐批分配库存预占（只写预占，不减在库量）！
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_online_place_order(
    IN  p_order_no     VARCHAR(24),
    IN  p_card_no      VARCHAR(20),
    IN  p_buyer_id     VARCHAR(16),
    IN  p_zone_id      VARCHAR(16),
    IN  p_address      VARCHAR(255),
    IN  p_items_json   JSON,
    IN  p_ordered_at   DATETIME,
    OUT o_warehouse_id VARCHAR(16)
)
BEGIN
    DECLARE v_now          DATETIME;
    DECLARE v_ord_date     DATE;
    DECLARE v_sku_cnt      INT DEFAULT 0;
    DECLARE v_chosen_wh    VARCHAR(16) DEFAULT NULL;
    DECLARE v_items_amt    DECIMAL(12,2) DEFAULT 0.00;
    DECLARE v_shipping_fee DECIMAL(10,2) DEFAULT 0.00;

    -- 外层游标变量（订单行）
    DECLARE v_done_item INT DEFAULT 0;
    DECLARE v_line_no   INT;
    DECLARE v_sku_id    VARCHAR(16);
    DECLARE v_need_qty  INT;

    DECLARE cur_items CURSOR FOR
        SELECT line_no, sku_id, quantity
        FROM sales_order_item
        WHERE order_no = p_order_no
        ORDER BY line_no;

    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done_item = 1;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_now = COALESCE(p_ordered_at, NOW());
    SET v_ord_date = DATE(v_now);

    IF (p_card_no IS NULL) = (p_buyer_id IS NULL) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '线上下单失败（C08）：会员卡号与非会员购买人编号必须二选一';
    END IF;

    IF JSON_LENGTH(p_items_json) IS NULL OR JSON_LENGTH(p_items_json) = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '线上下单失败：选购商品清单不能为空';
    END IF;

    -- 校验配送区域是否有任何云仓覆盖（F09）
    IF NOT EXISTS (SELECT 1 FROM warehouse_coverage WHERE zone_id = p_zone_id) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '地址超区（F09/R05）：当前收货地址所在区域暂无云仓配送覆盖';
    END IF;

    -- 保留 START TRANSACTION 的事务边界，并仅为本次下单使用新快照。
    COMMIT;
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
    START TRANSACTION;

    -- 统计订单中不同 SKU 数量（供整单齐套核对）
    SELECT COUNT(DISTINCT jt.sku_id) INTO v_sku_cnt
    FROM JSON_TABLE(
        p_items_json, '$[*]'
        COLUMNS (sku_id VARCHAR(16) PATH '$.sku_id')
    ) AS jt;

    -- 预选能够单仓整单承接（覆盖该区域 + 温层全部兼容 + 各SKU可售量>=需求量）的云仓
    SELECT wc.warehouse_id INTO v_chosen_wh
    FROM warehouse_coverage AS wc
    JOIN inventory_location AS il ON il.location_id = wc.warehouse_id
    JOIN (
        SELECT sku_id, SUM(qty) AS req_qty
        FROM JSON_TABLE(
            p_items_json, '$[*]'
            COLUMNS (
                sku_id VARCHAR(16) PATH '$.sku_id',
                qty    INT         PATH '$.qty'
            )
        ) AS j
        GROUP BY sku_id
    ) AS req ON 1 = 1
    JOIN product_sku AS ps ON ps.sku_id = req.sku_id
    WHERE wc.zone_id = p_zone_id
      AND ps.online_saleable = 1
      AND (p_card_no IS NOT NULL OR ps.member_only = 0)
      AND fn_storage_compatible(il.storage_condition, ps.storage_condition) = 1
      AND fn_get_warehouse_sku_available(wc.warehouse_id, req.sku_id, v_ord_date) >= req.req_qty
    GROUP BY wc.warehouse_id
    HAVING COUNT(DISTINCT req.sku_id) = v_sku_cnt
    ORDER BY wc.warehouse_id
    LIMIT 1;

    -- 若未找到可整单承接的云仓，区分具体拒绝原因抛出清晰业务提示
    IF v_chosen_wh IS NULL THEN
        IF EXISTS (
            SELECT 1
            FROM JSON_TABLE(p_items_json, '$[*]' COLUMNS (sku_id VARCHAR(16) PATH '$.sku_id')) AS j
            JOIN product_sku AS ps ON ps.sku_id = j.sku_id
            WHERE ps.online_saleable = 0
        ) THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '线上下单失败：选购清单包含仅限门店销售的商品';
        END IF;

        IF p_card_no IS NULL AND EXISTS (
            SELECT 1
            FROM JSON_TABLE(p_items_json, '$[*]' COLUMNS (sku_id VARCHAR(16) PATH '$.sku_id')) AS j
            JOIN product_sku AS ps ON ps.sku_id = j.sku_id
            WHERE ps.member_only = 1
        ) THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '线上下单失败（R04）：非会员不可购买“仅会员可购”专享商品';
        END IF;

        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '选仓失败（F10/R05）：覆盖该区域的云仓均不满足温层要求或单仓可售库存不足（不支持跨仓拆单）';
    END IF;

    -- 【并发控制关键点】：对选定云仓内本单涉及 SKU 的所有批次库存加排他行锁（FOR UPDATE OF bi）
    SELECT COUNT(*) INTO v_done_item
    FROM batch_inventory AS bi
    JOIN product_batch AS pb ON pb.batch_no = bi.batch_no
    WHERE bi.location_id = v_chosen_wh
      AND pb.sku_id IN (
          SELECT jt.sku_id
          FROM JSON_TABLE(p_items_json, '$[*]' COLUMNS (sku_id VARCHAR(16) PATH '$.sku_id')) AS jt
      )
    FOR UPDATE OF bi;

    -- 计算商品总额与运费（会员满99免运否则15元；非会员固定15元）
    SELECT SUM(jt.qty * IF(p_card_no IS NOT NULL, ps.member_price, ps.non_member_price))
    INTO v_items_amt
    FROM JSON_TABLE(
        p_items_json, '$[*]'
        COLUMNS (sku_id VARCHAR(16) PATH '$.sku_id', qty INT PATH '$.qty')
    ) AS jt
    JOIN product_sku AS ps ON ps.sku_id = jt.sku_id;

    IF p_card_no IS NOT NULL AND v_items_amt >= 99.00 THEN
        SET v_shipping_fee = 0.00;
    ELSE
        SET v_shipping_fee = 15.00;
    END IF;

    -- 创建待支付线上订单头并锁定履约云仓（F11）
    INSERT INTO sales_order (
        order_no, card_no, buyer_id, fulfill_location_id, zone_id,
        cashier_id, ordered_at, shipping_fee, address_snapshot, order_status
    ) VALUES (
        p_order_no, p_card_no, p_buyer_id, v_chosen_wh, p_zone_id,
        NULL, v_now, v_shipping_fee, p_address, '待支付'
    );

    -- 插入订单明细（按会员/非会员写入成交单价快照）
    INSERT INTO sales_order_item (order_no, line_no, sku_id, quantity, deal_price)
    SELECT
        p_order_no,
        jt.line_no,
        jt.sku_id,
        jt.qty,
        IF(p_card_no IS NOT NULL, ps.member_price, ps.non_member_price)
    FROM JSON_TABLE(
        p_items_json, '$[*]'
        COLUMNS (
            line_no INT         PATH '$.line_no',
            sku_id  VARCHAR(16) PATH '$.sku_id',
            qty     INT         PATH '$.qty'
        )
    ) AS jt
    JOIN product_sku AS ps ON ps.sku_id = jt.sku_id;

    -- 按 FEFO（先到期先出）为每条订单明细逐批写入库存预占（F12）
    SET v_done_item = 0;
    OPEN cur_items;
    item_loop: LOOP
        FETCH cur_items INTO v_line_no, v_sku_id, v_need_qty;
        IF v_done_item = 1 THEN
            LEAVE item_loop;
        END IF;

        BEGIN
            DECLARE v_done_batch INT DEFAULT 0;
            DECLARE v_stock_id   BIGINT;
            DECLARE v_avail_qty  INT;
            DECLARE v_alloc_qty  INT;

            DECLARE cur_batches CURSOR FOR
                SELECT
                    bi.stock_item_id,
                    (bi.on_hand_qty - COALESCE(res.act_qty, 0)) AS avail_qty
                FROM batch_inventory AS bi
                JOIN product_batch AS pb ON pb.batch_no = bi.batch_no
                LEFT JOIN (
                    SELECT stock_item_id, SUM(reserved_qty) AS act_qty
                    FROM stock_reservation
                    WHERE reservation_status = '有效'
                    GROUP BY stock_item_id
                ) AS res ON res.stock_item_id = bi.stock_item_id
                WHERE bi.location_id = v_chosen_wh
                  AND pb.sku_id = v_sku_id
                  AND bi.batch_status IN ('正常可售', '临期预警')
                  AND pb.expiry_date >= v_ord_date
                  AND (bi.on_hand_qty - COALESCE(res.act_qty, 0)) > 0
                ORDER BY pb.expiry_date ASC, bi.stock_item_id ASC;

            DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done_batch = 1;

            OPEN cur_batches;
            batch_loop: LOOP
                IF v_need_qty <= 0 THEN
                    LEAVE batch_loop;
                END IF;
                FETCH cur_batches INTO v_stock_id, v_avail_qty;
                IF v_done_batch = 1 THEN
                    LEAVE batch_loop;
                END IF;

                SET v_alloc_qty = LEAST(v_need_qty, v_avail_qty);
                INSERT INTO stock_reservation (
                    order_no, line_no, stock_item_id, reserved_qty, reservation_status, reserved_at
                ) VALUES (
                    p_order_no, v_line_no, v_stock_id, v_alloc_qty, '有效', v_now
                );
                SET v_need_qty = v_need_qty - v_alloc_qty;
            END LOOP;
            CLOSE cur_batches;

            IF v_need_qty > 0 THEN
                SIGNAL SQLSTATE '45000'
                    SET MESSAGE_TEXT = '并发预占失败（C01）：加锁复核后云仓可售库存已被其他并发订单抢占';
            END IF;
        END;
    END LOOP;
    CLOSE cur_items;

    SET o_warehouse_id = v_chosen_wh;
    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.6 线上订单支付确认（F13）
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_online_pay(
    IN p_order_no       VARCHAR(24),
    IN p_payment_txn_no VARCHAR(28),
    IN p_payment_method VARCHAR(20),
    IN p_paid_at        DATETIME
)
BEGIN
    DECLARE v_now     DATETIME;
    DECLARE v_status  VARCHAR(20);
    DECLARE v_payable DECIMAL(12,2);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_now = COALESCE(p_paid_at, NOW());

    START TRANSACTION;

    SELECT order_status INTO v_status
    FROM sales_order WHERE order_no = p_order_no FOR UPDATE;

    IF v_status IS NULL OR v_status <> '待支付' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '线上支付失败：订单不存在或当前不处于“待支付”状态';
    END IF;

    SELECT payable_amount INTO v_payable
    FROM v_order_summary WHERE order_no = p_order_no;

    INSERT INTO payment_record (
        payment_txn_no, order_no, payment_method, amount, paid_at, payment_status
    ) VALUES (
        p_payment_txn_no, p_order_no, p_payment_method, v_payable, v_now, '支付成功'
    );

    UPDATE sales_order
    SET order_status = '已支付'
    WHERE order_no = p_order_no;

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 记录一笔已确认失败的支付尝试。订单仍可重试，预占由取消流程释放。
CREATE PROCEDURE sp_online_pay_failed(
    IN p_order_no        VARCHAR(24),
    IN p_payment_txn_no  VARCHAR(28),
    IN p_payment_method  VARCHAR(20),
    IN p_attempted_at   DATETIME
)
record_failure: BEGIN
    DECLARE v_status   VARCHAR(20);
    DECLARE v_zone_id  VARCHAR(16);
    DECLARE v_payable  DECIMAL(12,2);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT order_status, zone_id INTO v_status, v_zone_id
    FROM sales_order WHERE order_no = p_order_no FOR UPDATE;

    -- 同一渠道流水的失败结果重传时保留首次记录。
    IF EXISTS (
        SELECT 1 FROM payment_record
        WHERE payment_txn_no = p_payment_txn_no
          AND order_no = p_order_no
          AND payment_method = p_payment_method
          AND payment_status = '支付失败'
    ) THEN
        COMMIT;
        LEAVE record_failure;
    END IF;

    IF v_status IS NULL OR v_status <> '待支付' OR v_zone_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '记录支付失败：仅待支付的线上订单可登记失败尝试';
    END IF;

    SELECT payable_amount INTO v_payable
    FROM v_order_summary WHERE order_no = p_order_no;

    INSERT INTO payment_record (
        payment_txn_no, order_no, payment_method, amount, paid_at, payment_status
    ) VALUES (
        p_payment_txn_no, p_order_no, p_payment_method, v_payable,
        COALESCE(p_attempted_at, NOW()), '支付失败'
    );

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.7 线上订单出库前取消与释放预占（F14 / R06 / R07）：
--     仅允许“待支付”或“已支付”（出库前）取消；只释放预占量，不改动实物在库量；
--     若已支付则将支付记录置为“已撤销”。
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_online_cancel_order(
    IN p_order_no     VARCHAR(24),
    IN p_cancelled_at DATETIME
)
BEGIN
    DECLARE v_status   VARCHAR(20);
    DECLARE v_loc_id   VARCHAR(16);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT order_status, fulfill_location_id INTO v_status, v_loc_id
    FROM sales_order WHERE order_no = p_order_no FOR UPDATE;

    IF v_status IS NULL OR fn_location_type(v_loc_id) <> '云仓' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '取消订单失败：线上订单不存在';
    END IF;

    IF v_status NOT IN ('待支付', '已支付') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '取消订单被拒（R07）：订单已出库或已完结，不可取消，请走售后退货流程';
    END IF;

    -- 释放全部有效库存预占（实物在库量保持不变，可售余额立即恢复）
    UPDATE stock_reservation
    SET reservation_status = '已释放'
    WHERE order_no = p_order_no
      AND reservation_status = '有效';

    -- 若已支付，将原支付流水标记为“已撤销”
    IF v_status = '已支付' THEN
        UPDATE payment_record
        SET payment_status = '已撤销'
        WHERE order_no = p_order_no
          AND payment_status = '支付成功';
    END IF;

    UPDATE sales_order
    SET order_status = '已取消'
    WHERE order_no = p_order_no;

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.8 云仓拣货出库与生成配送单（F15-F17 / R06 / C06）：
--     核验拣货员岗位与所属云仓 -> 锁定预占批次库存 -> 预占转为实际销售批次 ->
--     预占状态改为“已扣减” -> 写入“销售出库”流水（自动扣减在库量）及销售记账来源 ->
--     创建配送单（配送中） -> 订单状态推进为“已出库”！
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_online_pick_and_ship(
    IN p_order_no     VARCHAR(24),
    IN p_picker_id    VARCHAR(16),
    IN p_delivery_no  VARCHAR(24),
    IN p_carrier      VARCHAR(40),
    IN p_courier_name VARCHAR(40),
    IN p_shipped_at   DATETIME
)
BEGIN
    DECLARE v_now       DATETIME;
    DECLARE v_status    VARCHAR(20);
    DECLARE v_wh_id     VARCHAR(16);
    DECLARE v_emp_pos   VARCHAR(30);
    DECLARE v_emp_loc   VARCHAR(16);
    DECLARE v_done      INT DEFAULT 0;
    DECLARE v_line_no   INT;
    DECLARE v_stock_id  BIGINT;
    DECLARE v_res_qty   INT;
    DECLARE v_ledger_id BIGINT;

    DECLARE cur_res CURSOR FOR
        SELECT line_no, stock_item_id, reserved_qty
        FROM stock_reservation
        WHERE order_no = p_order_no
          AND reservation_status = '有效'
        ORDER BY stock_item_id, line_no;

    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_now = COALESCE(p_shipped_at, NOW());

    START TRANSACTION;

    SELECT order_status, fulfill_location_id INTO v_status, v_wh_id
    FROM sales_order WHERE order_no = p_order_no FOR UPDATE;

    IF v_status IS NULL OR v_status <> '已支付' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '拣货出库失败：订单必须处于“已支付”状态才可出库';
    END IF;

    SELECT position, location_id INTO v_emp_pos, v_emp_loc
    FROM employee WHERE employee_id = p_picker_id;
    IF v_emp_pos <> '云仓拣货出库员' OR v_emp_loc <> v_wh_id THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '拣货权限违规：经办人必须是归属该履约云仓的云仓拣货出库员';
    END IF;

    -- 锁定预占记录与对应批次库存
    SELECT COUNT(*) INTO v_done
    FROM batch_inventory AS bi
    JOIN stock_reservation AS sr ON sr.stock_item_id = bi.stock_item_id
    WHERE sr.order_no = p_order_no AND sr.reservation_status = '有效'
    FOR UPDATE;

    IF v_done = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '拣货出库失败：未找到有效的库存预占记录';
    END IF;

    SET v_done = 0;
    OPEN cur_res;
    ship_loop: LOOP
        FETCH cur_res INTO v_line_no, v_stock_id, v_res_qty;
        IF v_done = 1 THEN
            LEAVE ship_loop;
        END IF;

        -- 1) 登记实际销售批次
        INSERT INTO sales_batch_allocation (order_no, line_no, stock_item_id, sold_qty)
        VALUES (p_order_no, v_line_no, v_stock_id, v_res_qty);

        -- 2) 先将预占状态置为“已扣减”（释放有效预占占用），再写销售出库流水扣减实物在库量
        UPDATE stock_reservation
        SET reservation_status = '已扣减'
        WHERE order_no = p_order_no
          AND line_no = v_line_no
          AND stock_item_id = v_stock_id;

        -- 3) 写入销售出库流水与销售记账来源
        INSERT INTO stock_ledger (stock_item_id, change_type, change_qty, occurred_at)
        VALUES (v_stock_id, '销售出库', -v_res_qty, v_now);

        SET v_ledger_id = LAST_INSERT_ID();

        INSERT INTO ledger_src_sale (ledger_id, order_no)
        VALUES (v_ledger_id, p_order_no);
    END LOOP;
    CLOSE cur_res;

    -- 4) 生成配送单并推进订单状态为“已出库”
    INSERT INTO delivery_order (
        delivery_no, order_no, carrier, courier_name, delivery_status, delivered_at
    ) VALUES (
        p_delivery_no, p_order_no, p_carrier, p_courier_name, '配送中', NULL
    );

    UPDATE sales_order
    SET order_status = '已出库'
    WHERE order_no = p_order_no;

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.9 配送送达与订单完成确认（F17）
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_confirm_delivery(
    IN p_order_no     VARCHAR(24),
    IN p_delivered_at DATETIME
)
BEGIN
    DECLARE v_now DATETIME;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_now = COALESCE(p_delivered_at, NOW());

    START TRANSACTION;

    UPDATE delivery_order
    SET delivery_status = '已送达',
        delivered_at    = v_now
    WHERE order_no = p_order_no
      AND delivery_status IN ('待取货', '配送中');

    IF ROW_COUNT() = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '送达确认失败：未找到待送达的配送单';
    END IF;

    UPDATE sales_order
    SET order_status = '已完成'
    WHERE order_no = p_order_no;

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.10 扫描可售量并生成补货提醒（F18 / R08）：只生成待处理提醒快照，不自动转采购单
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_generate_replenishment_alerts(
    IN p_generated_at DATETIME
)
BEGIN
    DECLARE v_now DATETIME;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_now = COALESCE(p_generated_at, NOW());

    START TRANSACTION;

    INSERT INTO replenishment_alert (
        location_id, sku_id, available_snapshot, threshold_snapshot,
        generated_at, alert_status, po_no
    )
    SELECT
        c.location_id,
        c.sku_id,
        c.saleable_available_qty,
        c.reorder_threshold,
        v_now,
        '待处理',
        NULL
    FROM v_replenishment_candidates AS c
    WHERE NOT EXISTS (
        SELECT 1 FROM replenishment_alert AS ra
        WHERE ra.location_id = c.location_id
          AND ra.sku_id = c.sku_id
          AND ra.alert_status IN ('待处理', '已转采购')
    );

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.11 采购到货分批验收与合格批次建档入库（F20-F21 / R09 / C05）：
--      入参 p_lines_json 示例：
--      '[{"line_no":1,"po_item_id":1,"supplier_lot_no":"LOT01","received_qty":50,
--         "measured_storage_condition":"冷藏","line_result":"合格",
--         "batch_no":"B20261201SKU01A","manufacturer_id":"MFR001",
--         "production_date":"2026-12-01","expiry_date":"2026-12-16"}]'
--      合格行同事务完成：建商品批次 -> 建/初始化批次库存 -> 写实收明细 -> 写收货入库流水 + 收货记账来源；
--      拒收行：仅写实收明细留存来货证据，不建批次、不入库存！自动更新采购单状态并解除已补足的补货提醒。
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_receive_goods(
    IN p_receipt_no           VARCHAR(24),
    IN p_po_no                VARCHAR(24),
    IN p_received_location_id VARCHAR(16),
    IN p_inspector_id         VARCHAR(16),
    IN p_lines_json           JSON,
    IN p_inspected_at         DATETIME
)
BEGIN
    DECLARE v_now           DATETIME;
    DECLARE v_po_status     VARCHAR(20);
    DECLARE v_total_lines   INT DEFAULT 0;
    DECLARE v_qual_lines    INT DEFAULT 0;
    DECLARE v_overall_res   VARCHAR(20);

    DECLARE v_done          INT DEFAULT 0;
    DECLARE v_line_no       INT;
    DECLARE v_po_item_id    BIGINT;
    DECLARE v_sup_lot       VARCHAR(40);
    DECLARE v_rcv_qty       INT;
    DECLARE v_meas_cond     VARCHAR(20);
    DECLARE v_line_res      VARCHAR(20);
    DECLARE v_batch_no      VARCHAR(28);
    DECLARE v_mfr_id        VARCHAR(16);
    DECLARE v_prod_date     DATE;
    DECLARE v_exp_date      DATE;

    DECLARE v_sku_id        VARCHAR(16);
    DECLARE v_stock_item_id BIGINT;
    DECLARE v_ledger_id     BIGINT;
    DECLARE v_unfin_cnt     INT DEFAULT 0;
    DECLARE v_any_rcv_cnt   INT DEFAULT 0;

    DECLARE cur_lines CURSOR FOR
        SELECT
            jt.line_no, jt.po_item_id, jt.supplier_lot_no, jt.received_qty,
            jt.measured_storage_condition, jt.line_result,
            jt.batch_no, jt.manufacturer_id, jt.production_date, jt.expiry_date
        FROM JSON_TABLE(
            p_lines_json, '$[*]'
            COLUMNS (
                line_no                    INT         PATH '$.line_no',
                po_item_id                 BIGINT      PATH '$.po_item_id',
                supplier_lot_no            VARCHAR(40) PATH '$.supplier_lot_no',
                received_qty               INT         PATH '$.received_qty',
                measured_storage_condition VARCHAR(20) PATH '$.measured_storage_condition',
                line_result                VARCHAR(20) PATH '$.line_result',
                batch_no                   VARCHAR(28) PATH '$.batch_no',
                manufacturer_id            VARCHAR(16) PATH '$.manufacturer_id',
                production_date            DATE        PATH '$.production_date',
                expiry_date                DATE        PATH '$.expiry_date'
            )
        ) AS jt
        ORDER BY jt.line_no;

    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_now = COALESCE(p_inspected_at, NOW());

    IF JSON_LENGTH(p_lines_json) IS NULL OR JSON_LENGTH(p_lines_json) = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '到货验收失败：实收明细行不能为空';
    END IF;

    START TRANSACTION;

    SELECT po_status INTO v_po_status
    FROM purchase_order WHERE po_no = p_po_no FOR UPDATE;

    IF v_po_status IS NULL OR v_po_status IN ('已完成', '已取消') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '到货验收失败：采购单不存在，或已完成/已取消';
    END IF;

    -- 根据各行验收结果自动汇总验收单头结果（全部合格 / 部分合格 / 全部拒收）
    SELECT
        COUNT(*),
        SUM(CASE WHEN jt.line_result = '合格' THEN 1 ELSE 0 END)
    INTO v_total_lines, v_qual_lines
    FROM JSON_TABLE(
        p_lines_json, '$[*]'
        COLUMNS (line_result VARCHAR(20) PATH '$.line_result')
    ) AS jt;

    IF v_qual_lines = v_total_lines THEN
        SET v_overall_res = '全部合格';
    ELSEIF v_qual_lines = 0 THEN
        SET v_overall_res = '全部拒收';
    ELSE
        SET v_overall_res = '部分合格';
    END IF;

    INSERT INTO goods_receipt (
        receipt_no, po_no, received_location_id, inspector_id, inspected_at, inspection_result
    ) VALUES (
        p_receipt_no, p_po_no, p_received_location_id, p_inspector_id, v_now, v_overall_res
    );

    SET v_done = 0;
    OPEN cur_lines;
    rcv_loop: LOOP
        FETCH cur_lines INTO
            v_line_no, v_po_item_id, v_sup_lot, v_rcv_qty,
            v_meas_cond, v_line_res, v_batch_no, v_mfr_id, v_prod_date, v_exp_date;
        IF v_done = 1 THEN
            LEAVE rcv_loop;
        END IF;

        SELECT sku_id INTO v_sku_id
        FROM purchase_order_item WHERE po_item_id = v_po_item_id FOR UPDATE;

        IF v_line_res = '合格' THEN
            -- 1) 若商品批次尚未建档，则新建商品批次档案
            IF NOT EXISTS (SELECT 1 FROM product_batch WHERE batch_no = v_batch_no) THEN
                INSERT INTO product_batch (
                    batch_no, sku_id, manufacturer_id, production_date, expiry_date
                ) VALUES (
                    v_batch_no, v_sku_id, v_mfr_id, v_prod_date, v_exp_date
                );
            END IF;

            -- 2) 确保该收货地点的批次库存行存在（初始在库量为0，由后续入库流水触发器统一累加）
            IF NOT EXISTS (
                SELECT 1 FROM batch_inventory
                WHERE location_id = p_received_location_id AND batch_no = v_batch_no
            ) THEN
                INSERT INTO batch_inventory (location_id, batch_no, on_hand_qty, batch_status)
                VALUES (p_received_location_id, v_batch_no, 0, '正常可售');
            END IF;

            SELECT stock_item_id INTO v_stock_item_id
            FROM batch_inventory
            WHERE location_id = p_received_location_id AND batch_no = v_batch_no
            FOR UPDATE;

            -- 3) 写入合格实收明细（触发器 trg_gri_bi_check 校验不超采、温层相符、地点一致）
            INSERT INTO goods_receipt_item (
                receipt_no, line_no, po_item_id, supplier_lot_no,
                received_qty, measured_storage_condition, line_result, created_batch_no
            ) VALUES (
                p_receipt_no, v_line_no, v_po_item_id, v_sup_lot,
                v_rcv_qty, v_meas_cond, '合格', v_batch_no
            );

            -- 4) 写入收货入库流水（触发器自动增加 on_hand_qty）与收货记账来源
            INSERT INTO stock_ledger (stock_item_id, change_type, change_qty, occurred_at)
            VALUES (v_stock_item_id, '收货入库', v_rcv_qty, v_now);

            SET v_ledger_id = LAST_INSERT_ID();

            INSERT INTO ledger_src_receipt (ledger_id, receipt_no, line_no)
            VALUES (v_ledger_id, p_receipt_no, v_line_no);
        ELSE
            -- 拒收行：仅记录来货批号与异常实测条件，created_batch_no 置 NULL，不产生批次库存与流水
            INSERT INTO goods_receipt_item (
                receipt_no, line_no, po_item_id, supplier_lot_no,
                received_qty, measured_storage_condition, line_result, created_batch_no
            ) VALUES (
                p_receipt_no, v_line_no, v_po_item_id, v_sup_lot,
                v_rcv_qty, v_meas_cond, '拒收', NULL
            );
        END IF;
    END LOOP;
    CLOSE cur_lines;

    -- 更新采购单状态（全部行收满 -> 已完成；有合格收货但未满 -> 部分收货）
    SELECT
        SUM(CASE WHEN pending_qty > 0 THEN 1 ELSE 0 END),
        SUM(CASE WHEN received_qty > 0 THEN 1 ELSE 0 END)
    INTO v_unfin_cnt, v_any_rcv_cnt
    FROM v_po_item_received
    WHERE po_no = p_po_no;

    IF v_unfin_cnt = 0 THEN
        UPDATE purchase_order SET po_status = '已完成' WHERE po_no = p_po_no;
    ELSEIF v_any_rcv_cnt > 0 THEN
        UPDATE purchase_order SET po_status = '部分收货' WHERE po_no = p_po_no;
    END IF;

    -- 若关联了补货提醒且最新可售量已恢复至补货阈值及以上，自动将提醒置为“已解除”
    UPDATE replenishment_alert AS ra
    SET ra.alert_status = '已解除'
    WHERE ra.po_no = p_po_no
      AND ra.alert_status IN ('待处理', '已转采购')
      AND fn_get_warehouse_sku_available(ra.location_id, ra.sku_id, DATE(v_now)) >= ra.threshold_snapshot;

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.12 提交退货申请（线上/线下通用入口，F22, F27-F28 / R10 / C03）：
--      入参 p_items_json 示例：'[{"return_line_no":1,"allocation_id":1,"requested_qty":1}]'
--      统一校验：原订单状态（已完成/退货中）、30天退货时限、按销售批次锁定并校验剩余可退数量；
--      渠道自动分流：原订单为云仓 -> 状态置“待审核”；原订单为门店 -> 状态置“待查验”；原订单推进为“退货中”。
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_apply_return(
    IN p_return_no           VARCHAR(24),
    IN p_order_no            VARCHAR(24),
    IN p_receive_location_id VARCHAR(16), -- 线下到店退货可传入门店编号，线上申请时可传NULL
    IN p_reason              VARCHAR(200),
    IN p_items_json          JSON,
    IN p_applied_at          DATETIME
)
BEGIN
    DECLARE v_now         DATETIME;
    DECLARE v_ord_status  VARCHAR(20);
    DECLARE v_ord_time    DATETIME;
    DECLARE v_fulfill_loc VARCHAR(16);
    DECLARE v_init_status VARCHAR(20);
    DECLARE v_dummy       INT;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_now = COALESCE(p_applied_at, NOW());

    IF JSON_LENGTH(p_items_json) IS NULL OR JSON_LENGTH(p_items_json) = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '退货申请失败：退货明细行不能为空';
    END IF;

    START TRANSACTION;

    SELECT order_status, ordered_at, fulfill_location_id
    INTO v_ord_status, v_ord_time, v_fulfill_loc
    FROM sales_order WHERE order_no = p_order_no FOR UPDATE;

    IF v_ord_status IS NULL OR v_ord_status NOT IN ('已完成', '退货中') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '退货申请失败：仅“已完成”或“退货中”（部分退货后余量）的订单可申请退货';
    END IF;

    -- 规则 R10：校验 30 天退货受理时限
    IF DATEDIFF(DATE(v_now), DATE(v_ord_time)) > 30 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '退货超期被拒（R10）：已超过原订单成交后30天退货受理时限';
    END IF;

    -- 锁定本单关联的实际销售批次行，串行化并发退货申请
    SELECT COUNT(*) INTO v_dummy
    FROM sales_batch_allocation
    WHERE order_no = p_order_no
    FOR UPDATE;

    SET v_init_status = IF(fn_location_type(v_fulfill_loc) = '云仓', '待审核', '待查验');

    INSERT INTO return_order (
        return_no, order_no, receive_location_id, inspector_id,
        applied_at, reason, review_result, reject_reason, signed_at, return_status
    ) VALUES (
        p_return_no, p_order_no, p_receive_location_id, NULL,
        v_now, p_reason, NULL, NULL, NULL, v_init_status
    );

    -- 插入退货明细（触发器 trg_ri_bi_check 逐行校验 fn_returnable_qty 防超退）
    INSERT INTO return_item (
        return_no, return_line_no, allocation_id, requested_qty,
        approved_qty, qc_result, disposal_method, disposed_at
    )
    SELECT
        p_return_no,
        jt.return_line_no,
        jt.allocation_id,
        jt.requested_qty,
        NULL, NULL, NULL, NULL
    FROM JSON_TABLE(
        p_items_json, '$[*]'
        COLUMNS (
            return_line_no INT    PATH '$.return_line_no',
            allocation_id  BIGINT PATH '$.allocation_id',
            requested_qty  INT    PATH '$.requested_qty'
        )
    ) AS jt;

    IF v_ord_status = '已完成' THEN
        UPDATE sales_order SET order_status = '退货中' WHERE order_no = p_order_no;
    END IF;

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.13 线上退货审核（F23 / R11）：仅售后专员执行；驳回必填原因并恢复无其他进行中退货的原订单状态
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_review_return(
    IN p_return_no     VARCHAR(24),
    IN p_reviewer_id   VARCHAR(16),
    IN p_review_result VARCHAR(20),  -- '通过' 或 '驳回'
    IN p_reject_reason VARCHAR(200)
)
BEGIN
    DECLARE v_pos        VARCHAR(30);
    DECLARE v_ret_status VARCHAR(20);
    DECLARE v_order_no   VARCHAR(24);
    DECLARE v_active_cnt INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT position INTO v_pos FROM employee WHERE employee_id = p_reviewer_id;
    IF v_pos <> '售后专员' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '退货审核权限违规：仅售后专员可执行线上退货审核';
    END IF;

    SELECT return_status, order_no INTO v_ret_status, v_order_no
    FROM return_order WHERE return_no = p_return_no FOR UPDATE;

    IF v_ret_status IS NULL OR v_ret_status <> '待审核' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '退货审核失败：退货单不存在或不处于“待审核”状态';
    END IF;

    IF p_review_result = '通过' THEN
        UPDATE return_order
        SET inspector_id  = p_reviewer_id,
            review_result = '通过',
            reject_reason = NULL,
            return_status = '待寄回'
        WHERE return_no = p_return_no;
    ELSEIF p_review_result = '驳回' THEN
        IF p_reject_reason IS NULL OR TRIM(p_reject_reason) = '' THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '退货驳回违规（R11）：审核驳回时必须填写具体驳回原因';
        END IF;

        UPDATE return_order
        SET inspector_id  = p_reviewer_id,
            review_result = '驳回',
            reject_reason = p_reject_reason,
            return_status = '已驳回'
        WHERE return_no = p_return_no;

        -- 若该原订单下已无其他进行中的退货单，将订单从“退货中”恢复为“已完成”
        SELECT COUNT(*) INTO v_active_cnt
        FROM return_order
        WHERE order_no = v_order_no
          AND return_status NOT IN ('已驳回', '已结算');

        IF v_active_cnt = 0 THEN
            UPDATE sales_order SET order_status = '已完成' WHERE order_no = v_order_no;
        END IF;
    ELSE
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '退货审核参数错误：审核结果只能为“通过”或“驳回”';
    END IF;

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.14 线上退回商品签收与质检（F24 / R13）：
--      p_qc_json 为 SQL NULL 时签收。质检需提交每条退货明细的完整结果。
--      入参 p_qc_json 示例：
--      '[{"return_line_no":1,"approved_qty":1,"qc_result":"完好可售","disposal_method":"重新入库"}]'
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_receive_return_qc(
    IN p_return_no           VARCHAR(24),
    IN p_receive_location_id VARCHAR(16),
    IN p_inspector_id        VARCHAR(16),
    IN p_qc_json             JSON,
    IN p_signed_at           DATETIME
)
receive_return: BEGIN
    DECLARE v_ret_status        VARCHAR(20);
    DECLARE v_signed_location   VARCHAR(16);
    DECLARE v_emp_pos           VARCHAR(30);
    DECLARE v_item_count        INT;
    DECLARE v_valid_qc_count    INT;
    DECLARE v_approved_qty      BIGINT;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT return_status, receive_location_id INTO v_ret_status, v_signed_location
    FROM return_order WHERE return_no = p_return_no FOR UPDATE;

    IF v_ret_status IS NULL OR v_ret_status NOT IN ('待寄回', '已签收待质检') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '退货签收质检失败：退货单必须先经线上审核通过（待寄回）';
    END IF;

    SELECT position INTO v_emp_pos FROM employee WHERE employee_id = p_inspector_id;
    IF v_emp_pos IS NULL OR v_emp_pos NOT IN ('售后专员', '收货验收员', '库存管理员') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '质检权限违规：线上退货签收质检须由售后专员/收货验收员/库存管理员执行';
    END IF;

    IF p_receive_location_id IS NULL OR fn_location_type(p_receive_location_id) IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '签收地点必须是已登记的门店或云仓';
    END IF;

    IF v_ret_status = '已签收待质检' AND NOT (p_receive_location_id <=> v_signed_location) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '质检提交地点必须与签收地点一致';
    END IF;

    IF p_qc_json IS NULL THEN
        IF v_ret_status = '待寄回' THEN
            UPDATE return_order
            SET receive_location_id = p_receive_location_id,
                inspector_id        = p_inspector_id,
                signed_at           = COALESCE(p_signed_at, NOW()),
                return_status       = '已签收待质检'
            WHERE return_no = p_return_no;
        END IF;
        COMMIT;
        LEAVE receive_return;
    END IF;

    IF v_ret_status <> '已签收待质检' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '线上退货必须先签收，再提交质检明细';
    END IF;

    SELECT COUNT(*) INTO v_item_count FROM return_item WHERE return_no = p_return_no;

    IF JSON_TYPE(p_qc_json) <> 'ARRAY' OR v_item_count = 0 OR JSON_LENGTH(p_qc_json) <> v_item_count THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '请提交每条退货明细的完整质检结果';
    END IF;

    SELECT COUNT(DISTINCT ri.return_line_no), COALESCE(SUM(jt.approved_qty), 0)
    INTO v_valid_qc_count, v_approved_qty
    FROM JSON_TABLE(
        p_qc_json, '$[*]'
        COLUMNS (
            item            JSON        PATH '$',
            return_line_no  INT         PATH '$.return_line_no',
            approved_qty    INT         PATH '$.approved_qty',
            qc_result       VARCHAR(20) PATH '$.qc_result',
            disposal_method VARCHAR(20) PATH '$.disposal_method'
        )
    ) AS jt
    JOIN return_item AS ri
      ON ri.return_no = p_return_no AND ri.return_line_no = jt.return_line_no
    WHERE JSON_TYPE(JSON_EXTRACT(jt.item, '$.return_line_no')) = 'INTEGER'
      AND JSON_TYPE(JSON_EXTRACT(jt.item, '$.approved_qty')) = 'INTEGER'
      AND jt.approved_qty BETWEEN 0 AND ri.requested_qty
      AND jt.qc_result IS NOT NULL
      AND jt.disposal_method IS NOT NULL;

    IF v_valid_qc_count <> v_item_count THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '每条退货明细须填写一条有效质检结果';
    END IF;

    IF v_approved_qty = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '待退款的退货单至少要有一件核准退回商品';
    END IF;

    UPDATE return_item AS ri
    JOIN JSON_TABLE(
        p_qc_json, '$[*]'
        COLUMNS (
            return_line_no  INT         PATH '$.return_line_no',
            approved_qty    INT         PATH '$.approved_qty',
            qc_result       VARCHAR(20) PATH '$.qc_result',
            disposal_method VARCHAR(20) PATH '$.disposal_method'
        )
    ) AS jt ON jt.return_line_no = ri.return_line_no
    SET ri.approved_qty    = jt.approved_qty,
        ri.qc_result       = jt.qc_result,
        ri.disposal_method = jt.disposal_method
    WHERE ri.return_no = p_return_no;

    UPDATE return_order
    SET inspector_id  = p_inspector_id,
        return_status = '待退款'
    WHERE return_no = p_return_no;

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.15 线下门店退货现场查验（F28 / 加工 6.2 线下分支）：
--      可由门店收银员或驻店售后专员现场查验商品与小票，通过后直接转“待退款”（跳过线上6.3寄回环节）
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_store_inspect_return(
    IN p_return_no     VARCHAR(24),
    IN p_store_id      VARCHAR(16),
    IN p_inspector_id  VARCHAR(16),
    IN p_review_result VARCHAR(20), -- '通过' 或 '驳回'
    IN p_reject_reason VARCHAR(200),
    IN p_qc_json       JSON,
    IN p_inspected_at  DATETIME
)
BEGIN
    DECLARE v_now        DATETIME;
    DECLARE v_ret_status VARCHAR(20);
    DECLARE v_order_no   VARCHAR(24);
    DECLARE v_emp_pos    VARCHAR(30);
    DECLARE v_emp_loc    VARCHAR(16);
    DECLARE v_active_cnt INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_now = COALESCE(p_inspected_at, NOW());

    START TRANSACTION;

    IF fn_location_type(p_store_id) <> '门店' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '线下查验违规：受理地点必须为门店';
    END IF;

    SELECT position, location_id INTO v_emp_pos, v_emp_loc
    FROM employee WHERE employee_id = p_inspector_id;
    IF v_emp_pos NOT IN ('门店收银员', '售后专员') OR v_emp_loc <> p_store_id THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '线下查验权限违规：须由归属该门店的门店收银员或售后专员现场查验';
    END IF;

    SELECT return_status, order_no INTO v_ret_status, v_order_no
    FROM return_order WHERE return_no = p_return_no FOR UPDATE;

    IF v_ret_status IS NULL OR v_ret_status <> '待查验' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '线下查验失败：退货单不处于“待查验”状态';
    END IF;

    IF p_review_result = '驳回' THEN
        UPDATE return_order
        SET receive_location_id = p_store_id,
            inspector_id        = p_inspector_id,
            review_result       = '驳回',
            reject_reason       = COALESCE(p_reject_reason, '现场查验不符合退货条件'),
            signed_at           = v_now,
            return_status       = '已驳回'
        WHERE return_no = p_return_no;

        SELECT COUNT(*) INTO v_active_cnt
        FROM return_order
        WHERE order_no = v_order_no AND return_status NOT IN ('已驳回', '已结算');
        IF v_active_cnt = 0 THEN
            UPDATE sales_order SET order_status = '已完成' WHERE order_no = v_order_no;
        END IF;
    ELSE
        UPDATE return_item AS ri
        JOIN JSON_TABLE(
            p_qc_json, '$[*]'
            COLUMNS (
                return_line_no  INT         PATH '$.return_line_no',
                approved_qty    INT         PATH '$.approved_qty',
                qc_result       VARCHAR(20) PATH '$.qc_result',
                disposal_method VARCHAR(20) PATH '$.disposal_method'
            )
        ) AS jt ON jt.return_line_no = ri.return_line_no
        SET ri.approved_qty    = jt.approved_qty,
            ri.qc_result       = jt.qc_result,
            ri.disposal_method = jt.disposal_method
        WHERE ri.return_no = p_return_no;

        UPDATE return_order
        SET receive_location_id = p_store_id,
            inspector_id        = p_inspector_id,
            review_result       = '通过',
            reject_reason       = NULL,
            signed_at           = v_now,
            return_status       = '待退款'
        WHERE return_no = p_return_no;
    END IF;

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.16 退货退款结算、分摊与实物处置记账（加工 6.4 + 6.5 同事务闭环，F25-F26, F29-F30 / R12-R14 / C03-C04, C07）：
--      仅售后专员岗位有权执行！同事务完成：
--        1) 锁定原订单、退货单与原支付流水，按各退货行“核准数量 × 原成交单价”核算应退金额；
--        2) 写入退款记录 + 逐行写入退款分摊（单笔分摊之和严格等于退款金额）；
--        3) 实物处置记账：
--           - 完好可售（重新入库/门店上架）：在接收地点对应原批次上写入“退货入库 +approved_qty”流水与退货记账来源；
--           - 不可售（报损销毁）：写入一对流水“退货入库 +approved_qty”与“退货报损 -approved_qty”及退货记账来源，
--             净在库量增量为 0（绝不污染可售库存），同时在库存流水中完整留存退回与报损双重审计轨迹！
--        4) 退货单置为“已结算”，并检查原订单全部明细是否已全部退完：全退 -> “已退货”，部分退 -> 回到“已完成”（C07）。
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_refund_return(
    IN p_refund_no          VARCHAR(24),
    IN p_return_no          VARCHAR(24),
    IN p_payment_txn_no     VARCHAR(28),
    IN p_refund_operator_id VARCHAR(16),
    IN p_refunded_at        DATETIME
)
BEGIN
    DECLARE v_now            DATETIME;
    DECLARE v_order_no       VARCHAR(24);
    DECLARE v_ret_status     VARCHAR(20);
    DECLARE v_rec_loc        VARCHAR(16);
    DECLARE v_refund_total   DECIMAL(12,2) DEFAULT 0.00;
    DECLARE v_unreturned_qty INT DEFAULT 0;
    DECLARE v_active_ret_cnt INT DEFAULT 0;

    DECLARE v_done           INT DEFAULT 0;
    DECLARE v_ret_item_id    BIGINT;
    DECLARE v_appr_qty       INT;
    DECLARE v_disposal       VARCHAR(20);
    DECLARE v_deal_price     DECIMAL(10,2);
    DECLARE v_orig_batch     VARCHAR(28);
    DECLARE v_target_stock   BIGINT;
    DECLARE v_ledger_in      BIGINT;
    DECLARE v_ledger_loss    BIGINT;

    DECLARE cur_ret_items CURSOR FOR
        SELECT
            ri.return_item_id,
            ri.approved_qty,
            ri.disposal_method,
            soi.deal_price,
            orig_bi.batch_no
        FROM return_item AS ri
        JOIN sales_batch_allocation AS sba ON sba.allocation_id = ri.allocation_id
        JOIN sales_order_item AS soi ON soi.order_no = sba.order_no AND soi.line_no = sba.line_no
        JOIN batch_inventory AS orig_bi ON orig_bi.stock_item_id = sba.stock_item_id
        WHERE ri.return_no = p_return_no
          AND COALESCE(ri.approved_qty, 0) > 0
        ORDER BY ri.return_line_no;

    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_now = COALESCE(p_refunded_at, NOW());

    START TRANSACTION;

    -- 1) 锁定退货单、原销售订单与原支付记录（串行复核防并发重复退款）
    SELECT order_no, return_status, receive_location_id
    INTO v_order_no, v_ret_status, v_rec_loc
    FROM return_order WHERE return_no = p_return_no FOR UPDATE;

    IF v_ret_status IS NULL OR v_ret_status <> '待退款' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '退款结算失败：退货单不存在或不处于“待退款”状态';
    END IF;

    SELECT order_no INTO v_order_no
    FROM sales_order WHERE order_no = v_order_no FOR UPDATE;

    SELECT amount INTO v_refund_total
    FROM payment_record WHERE payment_txn_no = p_payment_txn_no FOR UPDATE;

    -- 2) 按本退货单全部核准退货行计算应退总额
    SELECT COALESCE(SUM(ri.approved_qty * soi.deal_price), 0.00)
    INTO v_refund_total
    FROM return_item AS ri
    JOIN sales_batch_allocation AS sba ON sba.allocation_id = ri.allocation_id
    JOIN sales_order_item AS soi ON soi.order_no = sba.order_no AND soi.line_no = sba.line_no
    WHERE ri.return_no = p_return_no;

    IF v_refund_total <= 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '退款结算失败：核准退货数量为0，无可退金额';
    END IF;

    -- 3) 写入退款记录（触发器 trg_rf_bi_check 校验售后专员岗位、原路支付与原支付/整单退款上限）
    INSERT INTO refund_record (
        refund_no, return_no, payment_txn_no, refund_operator_id, amount, refunded_at, refund_status
    ) VALUES (
        p_refund_no, p_return_no, p_payment_txn_no, p_refund_operator_id, v_refund_total, v_now, '退款成功'
    );

    -- 4) 逐行写入退款分摊并执行退回商品库存处置记账
    SET v_done = 0;
    OPEN cur_ret_items;
    ret_loop: LOOP
        FETCH cur_ret_items INTO v_ret_item_id, v_appr_qty, v_disposal, v_deal_price, v_orig_batch;
        IF v_done = 1 THEN
            LEAVE ret_loop;
        END IF;

        -- 写入退款分摊明细（触发器 trg_ra_bi_check 校验行级限额）
        INSERT INTO refund_allocation (refund_no, return_item_id, allocated_amount)
        VALUES (p_refund_no, v_ret_item_id, v_appr_qty * v_deal_price);

        -- 确保退货接收地点上存在该原销售批次的库存账项（如线上云仓出货但顾客退回门店场景）
        IF NOT EXISTS (
            SELECT 1 FROM batch_inventory
            WHERE location_id = v_rec_loc AND batch_no = v_orig_batch
        ) THEN
            INSERT INTO batch_inventory (location_id, batch_no, on_hand_qty, batch_status)
            VALUES (v_rec_loc, v_orig_batch, 0, '正常可售');
        END IF;

        SELECT stock_item_id INTO v_target_stock
        FROM batch_inventory
        WHERE location_id = v_rec_loc AND batch_no = v_orig_batch
        FOR UPDATE;

        IF v_disposal IN ('重新入库', '门店上架') THEN
            INSERT INTO stock_ledger (stock_item_id, change_type, change_qty, occurred_at)
            VALUES (v_target_stock, '退货入库', v_appr_qty, v_now);
            SET v_ledger_in = LAST_INSERT_ID();
            INSERT INTO ledger_src_return (ledger_id, return_item_id)
            VALUES (v_ledger_in, v_ret_item_id);
        ELSE
            -- 报损销毁：先记退货入库 +q，紧接着记退货报损 -q，实物净增 0 且全程留痕（R13）
            INSERT INTO stock_ledger (stock_item_id, change_type, change_qty, occurred_at)
            VALUES (v_target_stock, '退货入库', v_appr_qty, v_now);
            SET v_ledger_in = LAST_INSERT_ID();
            INSERT INTO ledger_src_return (ledger_id, return_item_id)
            VALUES (v_ledger_in, v_ret_item_id);

            INSERT INTO stock_ledger (stock_item_id, change_type, change_qty, occurred_at)
            VALUES (v_target_stock, '退货报损', -v_appr_qty, v_now);
            SET v_ledger_loss = LAST_INSERT_ID();
            INSERT INTO ledger_src_return (ledger_id, return_item_id)
            VALUES (v_ledger_loss, v_ret_item_id);
        END IF;

        UPDATE return_item
        SET disposed_at = v_now
        WHERE return_item_id = v_ret_item_id;
    END LOOP;
    CLOSE cur_ret_items;

    -- 5) 将退货单置为“已结算”（至此该单核准量正式计入 v_order_item_return_stats.returned_qty）
    UPDATE return_order
    SET return_status = '已结算'
    WHERE return_no = p_return_no;

    -- 6) 推进原销售订单状态机（C07）：全部明细均已退完 -> “已退货”；仍有剩余且无未结退货单 -> “已完成”
    SELECT COALESCE(SUM(remaining_qty), 0) INTO v_unreturned_qty
    FROM v_order_item_return_stats
    WHERE order_no = v_order_no;

    SELECT COUNT(*) INTO v_active_ret_cnt
    FROM return_order
    WHERE order_no = v_order_no
      AND return_status NOT IN ('已驳回', '已结算');

    IF v_unreturned_qty = 0 THEN
        UPDATE sales_order SET order_status = '已退货' WHERE order_no = v_order_no;
    ELSEIF v_active_ret_cnt = 0 THEN
        UPDATE sales_order SET order_status = '已完成' WHERE order_no = v_order_no;
    END IF;

    COMMIT;
END$$

-- ----------------------------------------------------------------------------
-- 4.17 库存盘点盈亏与日常报损调整（加工 5.3 / R02）：
--      入参 p_lines_json 示例：'[{"batch_no":"B...","change_qty":-2}]'
--      由归属该地点的库存管理员执行，同事务写入库存调整单 + 库存流水 + 调整记账来源！
-- ----------------------------------------------------------------------------
CREATE PROCEDURE sp_stock_adjustment(
    IN p_adjustment_no     VARCHAR(24),
    IN p_location_id       VARCHAR(16),
    IN p_operator_id       VARCHAR(16),
    IN p_adjustment_type   VARCHAR(20), -- '盘点盘盈' / '盘点盘亏' / '日常报损'
    IN p_adjustment_reason VARCHAR(200),
    IN p_lines_json        JSON,
    IN p_adjusted_at       DATETIME
)
BEGIN
    DECLARE v_now         DATETIME;
    DECLARE v_emp_pos     VARCHAR(30);
    DECLARE v_emp_loc     VARCHAR(16);
    DECLARE v_ledger_type VARCHAR(20);
    DECLARE v_done        INT DEFAULT 0;
    DECLARE v_batch_no    VARCHAR(28);
    DECLARE v_chg_qty     INT;
    DECLARE v_stock_id    BIGINT;
    DECLARE v_ledger_id   BIGINT;

    DECLARE cur_adj CURSOR FOR
        SELECT jt.batch_no, jt.change_qty
        FROM JSON_TABLE(
            p_lines_json, '$[*]'
            COLUMNS (
                batch_no   VARCHAR(28) PATH '$.batch_no',
                change_qty INT         PATH '$.change_qty'
            )
        ) AS jt;

    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_now = COALESCE(p_adjusted_at, NOW());

    SELECT position, location_id INTO v_emp_pos, v_emp_loc
    FROM employee WHERE employee_id = p_operator_id;
    IF v_emp_pos <> '库存管理员' OR v_emp_loc <> p_location_id THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = '盘点报损权限违规：执行人必须是归属该库存地点的库存管理员';
    END IF;

    SET v_ledger_type = CASE p_adjustment_type
        WHEN '盘点盘盈' THEN '盘盈'
        WHEN '盘点盘亏' THEN '盘亏'
        WHEN '日常报损' THEN '报损'
        ELSE NULL
    END;

    START TRANSACTION;

    INSERT INTO stock_adjustment (
        adjustment_no, location_id, operator_id, adjustment_type, adjustment_reason, adjusted_at
    ) VALUES (
        p_adjustment_no, p_location_id, p_operator_id, p_adjustment_type, p_adjustment_reason, v_now
    );

    SET v_done = 0;
    OPEN cur_adj;
    adj_loop: LOOP
        FETCH cur_adj INTO v_batch_no, v_chg_qty;
        IF v_done = 1 THEN
            LEAVE adj_loop;
        END IF;

        SELECT stock_item_id INTO v_stock_id
        FROM batch_inventory
        WHERE location_id = p_location_id AND batch_no = v_batch_no
        FOR UPDATE;

        IF v_stock_id IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '库存调整失败：指定地点不存在该批次库存记录';
        END IF;

        INSERT INTO stock_ledger (stock_item_id, change_type, change_qty, occurred_at)
        VALUES (v_stock_id, v_ledger_type, v_chg_qty, v_now);

        SET v_ledger_id = LAST_INSERT_ID();

        INSERT INTO ledger_src_adjustment (ledger_id, adjustment_no)
        VALUES (v_ledger_id, p_adjustment_no);
    END LOOP;
    CLOSE cur_adj;

    COMMIT;
END$$

DELIMITER ;

-- ============================================================================
-- 03_views_functions_triggers_procs.sql 结束
-- ============================================================================
