-- ============================================================================
-- 浙江大学《分布式文件系统及数据库技术》第一次大作业 · 第4章 数据库系统实现
-- 脚本名称：06_security_roles_grants.sql
-- 目标 DBMS：MySQL 8.0+
-- 说明：严格对照 Lecture 6 与《数据库实操开卷参考》第 26 页（CREATE ROLE / GRANT / REVOKE /
--       CREATE USER / SET DEFAULT ROLE / SHOW GRANTS），为第 1 章 1.3 节的全部 9 类业务岗位
--       外加 1 个线上订单系统接口角色（共 10 个数据库角色）落实【最小权限原则】：
--         1) 核心写操作通过封装好的事务存储过程（EXECUTE）对外暴露，不向一线岗位直接开放底层账表 DELETE/UPDATE；
--         2) 退款表（refund_record / refund_allocation）及退款存储过程（sp_refund_return）仅对售后专员开放；
--         3) 运营经理仅授予经营汇总与追溯只读视图的 SELECT 权限，禁止访问底层个人隐私明细或执行写操作；
--         4) 支持列级权限控制演示（如库存管理员仅允许更新批次状态与补货阈值指定列，不可手工篡改在库量！）。
-- ============================================================================

SET NAMES utf8mb4;
USE sams_ops;

-- ============================================================================
-- Part 1. 幂等清理既有演示用户与数据库角色（便于重复执行脚本）
-- ============================================================================

DROP USER IF EXISTS
    'u_membership_clerk'@'localhost',
    'u_cashier'@'localhost',
    'u_picker'@'localhost',
    'u_inventory_mgr'@'localhost',
    'u_purchaser'@'localhost',
    'u_receiver'@'localhost',
    'u_after_sales'@'localhost',
    'u_ops_manager'@'localhost',
    'u_sys_dba'@'localhost',
    'u_online_app'@'localhost';

DROP ROLE IF EXISTS
    'r_membership_clerk',
    'r_cashier',
    'r_picker',
    'r_inventory_mgr',
    'r_purchaser',
    'r_receiver',
    'r_after_sales',
    'r_ops_manager',
    'r_dba',
    'r_online_app';


-- ============================================================================
-- Part 2. 创建 10 个数据库角色（9 类内部岗位 + 1 类线上系统接口）
-- ============================================================================

CREATE ROLE
    'r_membership_clerk',  -- B1 会籍业务员
    'r_cashier',           -- B2 门店收银员
    'r_picker',            -- B3 云仓拣货出库员（兼配送状态交接）
    'r_inventory_mgr',     -- B5 库存管理员
    'r_purchaser',         -- B6 采购员
    'r_receiver',          -- B7 收货验收员
    'r_after_sales',       -- B8 售后专员
    'r_ops_manager',       -- B9 运营经理
    'r_dba',               -- 系统管理员（第1章1.3.1节说明由第4章数据库角色实现）
    'r_online_app';        -- 线上订单 App 服务端接口角色


-- ============================================================================
-- Part 3. 按最小权限原则（Principle of Least Privilege）为各角色精细化授权
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 3.1 会籍业务员（r_membership_clerk）：办卡、续费、激活亲友卡、查询有效期与缴费历史
-- ----------------------------------------------------------------------------
GRANT SELECT ON sams_ops.member                TO 'r_membership_clerk';
GRANT SELECT ON sams_ops.member_card           TO 'r_membership_clerk';
GRANT SELECT ON sams_ops.membership_period     TO 'r_membership_clerk';
GRANT SELECT ON sams_ops.membership_payment    TO 'r_membership_clerk';
GRANT SELECT ON sams_ops.v_card_validity_today TO 'r_membership_clerk';
-- 列级更新授权（Lecture 6 考点）：仅允许协助会员更新联系电话或挂失/恢复卡状态，不可篡改缴费金额
GRANT UPDATE (phone)                        ON sams_ops.member      TO 'r_membership_clerk';
GRANT UPDATE (holder_phone, card_status)    ON sams_ops.member_card TO 'r_membership_clerk';
GRANT EXECUTE ON FUNCTION  sams_ops.fn_is_card_valid     TO 'r_membership_clerk';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_open_membership   TO 'r_membership_clerk';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_renew_membership  TO 'r_membership_clerk';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_add_family_card   TO 'r_membership_clerk';

-- ----------------------------------------------------------------------------
-- 3.2 门店收银员（r_cashier）：扫码验卡、查商品价与门店批次、收银结账、受理线下退货申请与现场查验
--     注意：严禁授予 refund_record / sp_refund_return 权限！（退款仅对售后专员开放）
-- ----------------------------------------------------------------------------
GRANT SELECT ON sams_ops.product_sku                 TO 'r_cashier';
GRANT SELECT ON sams_ops.v_card_validity_today       TO 'r_cashier';
GRANT SELECT ON sams_ops.v_batch_inventory_available TO 'r_cashier';
GRANT SELECT ON sams_ops.v_order_summary             TO 'r_cashier';
GRANT SELECT ON sams_ops.sales_order_item            TO 'r_cashier';
GRANT SELECT ON sams_ops.sales_batch_allocation      TO 'r_cashier';
GRANT SELECT ON sams_ops.v_order_item_return_stats   TO 'r_cashier';
GRANT EXECUTE ON FUNCTION  sams_ops.fn_is_card_valid        TO 'r_cashier';
GRANT EXECUTE ON FUNCTION  sams_ops.fn_returnable_qty       TO 'r_cashier';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_store_checkout       TO 'r_cashier';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_apply_return         TO 'r_cashier';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_store_inspect_return TO 'r_cashier';

-- ----------------------------------------------------------------------------
-- 3.3 云仓拣货出库员（r_picker）：查看云仓待拣货订单、预占批次与配送单，执行拣货出库与送达确认
-- ----------------------------------------------------------------------------
GRANT SELECT ON sams_ops.sales_order                 TO 'r_picker';
GRANT SELECT ON sams_ops.sales_order_item            TO 'r_picker';
GRANT SELECT ON sams_ops.stock_reservation           TO 'r_picker';
GRANT SELECT ON sams_ops.delivery_order              TO 'r_picker';
GRANT SELECT ON sams_ops.v_batch_inventory_available TO 'r_picker';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_online_pick_and_ship TO 'r_picker';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_confirm_delivery     TO 'r_picker';

-- ----------------------------------------------------------------------------
-- 3.4 库存管理员（r_inventory_mgr）：全库批次库存/流水/正反向追溯查询、列级更新批次状态与阈值、盘点报损与生成补货提醒
--     列级权限亮点：仅授予 batch_inventory(batch_status) 的 UPDATE，严禁直接 UPDATE on_hand_qty！
-- ----------------------------------------------------------------------------
GRANT SELECT ON sams_ops.inventory_location          TO 'r_inventory_mgr';
GRANT SELECT ON sams_ops.product_sku                 TO 'r_inventory_mgr';
GRANT SELECT ON sams_ops.product_batch               TO 'r_inventory_mgr';
GRANT SELECT ON sams_ops.batch_inventory             TO 'r_inventory_mgr';
GRANT SELECT ON sams_ops.stock_reservation           TO 'r_inventory_mgr';
GRANT SELECT ON sams_ops.stock_adjustment            TO 'r_inventory_mgr';
GRANT SELECT ON sams_ops.stock_ledger                TO 'r_inventory_mgr';
GRANT SELECT ON sams_ops.replenishment_alert         TO 'r_inventory_mgr';
GRANT SELECT ON sams_ops.v_batch_inventory_available TO 'r_inventory_mgr';
GRANT SELECT ON sams_ops.v_location_sku_available    TO 'r_inventory_mgr';
GRANT SELECT ON sams_ops.v_replenishment_candidates  TO 'r_inventory_mgr';
GRANT SELECT ON sams_ops.v_batch_trace_forward       TO 'r_inventory_mgr';
GRANT SELECT ON sams_ops.v_batch_trace_backward      TO 'r_inventory_mgr';
GRANT UPDATE (batch_status)      ON sams_ops.batch_inventory TO 'r_inventory_mgr';
GRANT UPDATE (reorder_threshold) ON sams_ops.product_sku     TO 'r_inventory_mgr';
GRANT EXECUTE ON FUNCTION  sams_ops.fn_get_batch_available            TO 'r_inventory_mgr';
GRANT EXECUTE ON FUNCTION  sams_ops.fn_get_warehouse_sku_available    TO 'r_inventory_mgr';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_stock_adjustment               TO 'r_inventory_mgr';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_generate_replenishment_alerts  TO 'r_inventory_mgr';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_receive_return_qc              TO 'r_inventory_mgr';

-- ----------------------------------------------------------------------------
-- 3.5 采购员（r_purchaser）：维护供应商/生产厂商/资质/供货协议，查看补货提醒并下达采购单
-- ----------------------------------------------------------------------------
GRANT SELECT, INSERT, UPDATE ON sams_ops.supplier               TO 'r_purchaser';
GRANT SELECT, INSERT, UPDATE ON sams_ops.supplier_category      TO 'r_purchaser';
GRANT SELECT, INSERT, UPDATE ON sams_ops.supplier_qualification TO 'r_purchaser';
GRANT SELECT, INSERT, UPDATE ON sams_ops.supply_agreement       TO 'r_purchaser';
GRANT SELECT, INSERT, UPDATE ON sams_ops.manufacturer           TO 'r_purchaser';
GRANT SELECT, INSERT         ON sams_ops.purchase_order         TO 'r_purchaser';
GRANT SELECT, INSERT         ON sams_ops.purchase_order_item    TO 'r_purchaser';
GRANT UPDATE (po_status)     ON sams_ops.purchase_order         TO 'r_purchaser';
GRANT SELECT                 ON sams_ops.product_sku            TO 'r_purchaser';
GRANT SELECT                 ON sams_ops.replenishment_alert    TO 'r_purchaser';
GRANT UPDATE (alert_status, po_no) ON sams_ops.replenishment_alert TO 'r_purchaser';
GRANT SELECT                 ON sams_ops.v_po_item_received     TO 'r_purchaser';
GRANT SELECT                 ON sams_ops.v_replenishment_candidates TO 'r_purchaser';

-- ----------------------------------------------------------------------------
-- 3.6 收货验收员（r_receiver）：核对采购单待收明细，执行到货分批验收与合格入库（兼退货包裹签收质检）
-- ----------------------------------------------------------------------------
GRANT SELECT ON sams_ops.purchase_order       TO 'r_receiver';
GRANT SELECT ON sams_ops.purchase_order_item  TO 'r_receiver';
GRANT SELECT ON sams_ops.goods_receipt        TO 'r_receiver';
GRANT SELECT ON sams_ops.goods_receipt_item   TO 'r_receiver';
GRANT SELECT ON sams_ops.product_sku          TO 'r_receiver';
GRANT SELECT ON sams_ops.manufacturer         TO 'r_receiver';
GRANT SELECT ON sams_ops.v_po_item_received   TO 'r_receiver';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_receive_goods     TO 'r_receiver';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_receive_return_qc TO 'r_receiver';

-- ----------------------------------------------------------------------------
-- 3.7 售后专员（r_after_sales）：唯一拥有退款记录查询与退款存储过程（sp_refund_return）执行权的业务岗位！
-- ----------------------------------------------------------------------------
GRANT SELECT ON sams_ops.return_order               TO 'r_after_sales';
GRANT SELECT ON sams_ops.return_item                TO 'r_after_sales';
GRANT SELECT ON sams_ops.refund_record              TO 'r_after_sales';
GRANT SELECT ON sams_ops.refund_allocation          TO 'r_after_sales';
GRANT SELECT ON sams_ops.payment_record             TO 'r_after_sales';
GRANT SELECT ON sams_ops.sales_batch_allocation     TO 'r_after_sales';
GRANT SELECT ON sams_ops.v_order_summary            TO 'r_after_sales';
GRANT SELECT ON sams_ops.v_order_item_return_stats  TO 'r_after_sales';
GRANT SELECT ON sams_ops.v_return_summary           TO 'r_after_sales';
GRANT SELECT ON sams_ops.v_batch_trace_forward      TO 'r_after_sales';
GRANT EXECUTE ON FUNCTION  sams_ops.fn_returnable_qty       TO 'r_after_sales';
GRANT EXECUTE ON FUNCTION  sams_ops.fn_order_paid_amount    TO 'r_after_sales';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_apply_return         TO 'r_after_sales';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_review_return        TO 'r_after_sales';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_receive_return_qc    TO 'r_after_sales';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_store_inspect_return TO 'r_after_sales';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_refund_return        TO 'r_after_sales';

-- ----------------------------------------------------------------------------
-- 3.8 运营经理（r_ops_manager）：严格只读！仅授予经营汇总、库存概览与质量追溯视图的 SELECT 权限
-- ----------------------------------------------------------------------------
GRANT SELECT ON sams_ops.v_mgr_channel_sales_daily  TO 'r_ops_manager';
GRANT SELECT ON sams_ops.v_mgr_sku_return_rate      TO 'r_ops_manager';
GRANT SELECT ON sams_ops.v_location_sku_available   TO 'r_ops_manager';
GRANT SELECT ON sams_ops.v_replenishment_candidates TO 'r_ops_manager';
GRANT SELECT ON sams_ops.v_po_item_received         TO 'r_ops_manager';
GRANT SELECT ON sams_ops.v_return_summary           TO 'r_ops_manager';
GRANT SELECT ON sams_ops.v_batch_trace_backward     TO 'r_ops_manager';
GRANT SELECT ON sams_ops.v_audit_ledger_source      TO 'r_ops_manager';
GRANT SELECT ON sams_ops.v_audit_on_hand            TO 'r_ops_manager';

-- ----------------------------------------------------------------------------
-- 3.9 线上订单系统接口角色（r_online_app）：支撑 App 端商品浏览、非会员建档、选仓下单、支付、取消与退货申请
-- ----------------------------------------------------------------------------
GRANT SELECT ON sams_ops.product_sku                TO 'r_online_app';
GRANT SELECT ON sams_ops.delivery_zone              TO 'r_online_app';
GRANT SELECT ON sams_ops.warehouse_coverage         TO 'r_online_app';
GRANT SELECT ON sams_ops.v_location_sku_available   TO 'r_online_app';
GRANT SELECT ON sams_ops.v_order_summary            TO 'r_online_app';
GRANT SELECT ON sams_ops.v_order_item_return_stats  TO 'r_online_app';
GRANT SELECT ON sams_ops.delivery_order             TO 'r_online_app';
GRANT SELECT, INSERT ON sams_ops.guest_buyer        TO 'r_online_app';
GRANT EXECUTE ON FUNCTION  sams_ops.fn_is_card_valid                TO 'r_online_app';
GRANT EXECUTE ON FUNCTION  sams_ops.fn_get_warehouse_sku_available  TO 'r_online_app';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_online_place_order           TO 'r_online_app';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_online_pay                   TO 'r_online_app';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_online_pay_failed            TO 'r_online_app';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_online_cancel_order          TO 'r_online_app';
GRANT EXECUTE ON PROCEDURE sams_ops.sp_apply_return                 TO 'r_online_app';

-- ----------------------------------------------------------------------------
-- 3.10 系统管理员（r_dba）：全库完整控制权限并带 WITH GRANT OPTION
-- ----------------------------------------------------------------------------
GRANT ALL PRIVILEGES ON sams_ops.* TO 'r_dba' WITH GRANT OPTION;


-- ============================================================================
-- Part 4. 创建对应岗位数据库用户、绑定角色并启用默认角色（SET DEFAULT ROLE）
-- ============================================================================

CREATE USER 'u_membership_clerk'@'localhost' IDENTIFIED BY 'Sams#Mem2026!';
CREATE USER 'u_cashier'@'localhost'          IDENTIFIED BY 'Sams#Cash2026!';
CREATE USER 'u_picker'@'localhost'           IDENTIFIED BY 'Sams#Pick2026!';
CREATE USER 'u_inventory_mgr'@'localhost'    IDENTIFIED BY 'Sams#Inv2026!';
CREATE USER 'u_purchaser'@'localhost'        IDENTIFIED BY 'Sams#Po2026!';
CREATE USER 'u_receiver'@'localhost'         IDENTIFIED BY 'Sams#Rcv2026!';
CREATE USER 'u_after_sales'@'localhost'      IDENTIFIED BY 'Sams#After2026!';
CREATE USER 'u_ops_manager'@'localhost'      IDENTIFIED BY 'Sams#Mgr2026!';
CREATE USER 'u_sys_dba'@'localhost'          IDENTIFIED BY 'Sams#Dba2026!';
CREATE USER 'u_online_app'@'localhost'       IDENTIFIED BY 'Sams#App2026!';

GRANT 'r_membership_clerk' TO 'u_membership_clerk'@'localhost';
GRANT 'r_cashier'          TO 'u_cashier'@'localhost';
GRANT 'r_picker'           TO 'u_picker'@'localhost';
GRANT 'r_inventory_mgr'    TO 'u_inventory_mgr'@'localhost';
GRANT 'r_purchaser'        TO 'u_purchaser'@'localhost';
GRANT 'r_receiver'         TO 'u_receiver'@'localhost';
GRANT 'r_after_sales'      TO 'u_after_sales'@'localhost';
GRANT 'r_ops_manager'      TO 'u_ops_manager'@'localhost';
GRANT 'r_dba'              TO 'u_sys_dba'@'localhost';
GRANT 'r_online_app'       TO 'u_online_app'@'localhost';

SET DEFAULT ROLE ALL TO
    'u_membership_clerk'@'localhost',
    'u_cashier'@'localhost',
    'u_picker'@'localhost',
    'u_inventory_mgr'@'localhost',
    'u_purchaser'@'localhost',
    'u_receiver'@'localhost',
    'u_after_sales'@'localhost',
    'u_ops_manager'@'localhost',
    'u_sys_dba'@'localhost',
    'u_online_app'@'localhost';


-- ============================================================================
-- Part 5. 授权回收（REVOKE）标准语法演示与权限清单核验（Lecture 6 考点）
-- ============================================================================

-- 演示：先临时向门店收银员授予 refund_record 的只读查询权，随即依据最小权限审计用 REVOKE 回收！
GRANT SELECT ON sams_ops.refund_record TO 'r_cashier';
REVOKE SELECT ON sams_ops.refund_record FROM 'r_cashier';

-- 查看关键角色与用户的最终生效权限清单
SHOW GRANTS FOR 'r_cashier';
SHOW GRANTS FOR 'r_after_sales';
SHOW GRANTS FOR 'r_ops_manager';
SHOW GRANTS FOR 'r_inventory_mgr';
SHOW GRANTS FOR 'u_after_sales'@'localhost' USING 'r_after_sales';

/*
-------------------------------------------------------------------------------
【权限隔离与越权拦截实操验证语句（可分别用对应账号登录终端验证）】

1) 验证“门店收银员 u_cashier 无法越权查看退款表或调用退款存储过程”：
   mysql -u u_cashier -p'Sams#Cash2026!' sams_ops
   SELECT * FROM v_card_validity_today;                  -- [允许] 正常返回会员卡核验视图
   SELECT * FROM refund_record;                          -- [拒绝] ERROR 1142 (42000): SELECT command denied
   CALL sp_refund_return('RF_X','RO_X','PAY_X','EMP003',NOW()); -- [拒绝] ERROR 1370 (42000): execute command denied

2) 验证“运营经理 u_ops_manager 仅能查汇总视图，无法读会员隐私底表或改价格”：
   mysql -u u_ops_manager -p'Sams#Mgr2026!' sams_ops
   SELECT * FROM v_mgr_channel_sales_daily;              -- [允许] 正常查看渠道日度营收汇总
   SELECT * FROM member;                                 -- [拒绝] ERROR 1142 (42000): SELECT command denied
   UPDATE product_sku SET member_price = 1.00;           -- [拒绝] ERROR 1142 (42000): UPDATE command denied

3) 验证“库存管理员 u_inventory_mgr 列级权限——可冻结问题批次，但禁止手工篡改在库量”：
   mysql -u u_inventory_mgr -p'Sams#Inv2026!' sams_ops
   UPDATE batch_inventory SET batch_status = '质量冻结' WHERE stock_item_id = 1; -- [允许] 列级授权通过
   UPDATE batch_inventory SET on_hand_qty = 9999 WHERE stock_item_id = 1;        -- [拒绝] ERROR 1143 (42000): UPDATE command denied to user for column 'on_hand_qty'
-------------------------------------------------------------------------------
*/

-- ============================================================================
-- 06_security_roles_grants.sql 结束
-- ============================================================================
