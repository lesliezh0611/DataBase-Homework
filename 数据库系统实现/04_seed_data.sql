-- ============================================================================
-- 浙江大学《分布式文件系统及数据库技术》第一次大作业 · 第4章 数据库系统实现
-- 脚本名称：04_seed_data.sql
-- 目标 DBMS：MySQL 8.0+
-- 说明：构造高度真实、逻辑自洽、100% 经过存储过程与触发器校验的全业务链演示数据：
--   - 原型范围：1 个城市（杭州市）、1 个门店（ST001 西溪印象城店）、2 个云仓（WH001 全温层、WH002 无冷冻）
--   - 人员与身份：覆盖全部 9 类业务岗位的 18 名员工；6 名会员（含续费历史与已过期会籍）、9 张会员卡（主卡+亲友卡）；3 名非会员购买人
--   - 商品与供货：12 个典型山姆 Member's Mark SKU（常温/冷藏/冷冻、含仅会员专享、含仅门店现烤不可线上售）；
--                 5 家生产厂商、4 家供应商（含 1 家暂停合作/资质过期）、供货协议含续签历史
--   - 核心演示链闭环：
--       1) 补货提醒生成 -> 采购下单 -> 分批到货验收（含部分温控异常拒收 + 合格建档入库）
--       2) 冷藏鲜牛奶目标追溯批次 B20261201_MILK_A 同时发往门店与云仓，另有新批次 B20261203_MILK_B
--       3) 同一会籍下主卡门店结账、亲友卡线上下单（触发 FEFO 跨两批次凑单！）、非会员线上下单
--       4) 线上出库前取消释放预占、拣货出库配送送达、盘点盘亏与日常报损调整
--       5) 线上单品退货（完好可售重新入库）+ 线下质量问题退货（报损销毁双流水留痕）+ 原路退款与分摊
--       6) 完整覆盖全部 40 张基础表，且两条审计视图（v_audit_ledger_source / v_audit_on_hand）均保持 0 异常！
-- ============================================================================

SET NAMES utf8mb4;
USE sams_ops;

-- ============================================================================
-- Step 1. 库存地点（1 个门店 + 2 个云仓，ISA 继承全覆盖且互斥）与配送区域覆盖
-- ============================================================================

INSERT INTO inventory_location (location_id, location_name, address, storage_condition) VALUES
('ST001', '山姆杭州西溪印象城门店', '杭州市余杭区五常大道1号西溪印象城B1层',     '常温/冷藏/冷冻'),
('WH001', '山姆杭州城西紫金港云仓', '杭州市西湖区古墩路898号冷链智慧园A栋',       '常温/冷藏/冷冻'),
('WH002', '山姆杭州滨江奥体云仓',   '杭州市滨江区江南大道588号前置履约中心2号库', '常温/冷藏');
-- 注：WH002 故意配置为无“冷冻”能力，专门用于课堂汇报演示“含冷冻品订单自动排除 WH002 或选仓失败”！

INSERT INTO store (location_id, business_hours, stock_capacity) VALUES
('ST001', '08:00-22:00', 80000);

INSERT INTO cloud_warehouse (location_id, fulfillment_window, storage_capacity) VALUES
('WH001', '07:00-23:00', 25000),
('WH002', '07:30-22:30', 18000);

-- 配送区域（同一城市：杭州市，4 个区域体现单仓覆盖、双仓重叠覆盖与无仓超区）
INSERT INTO delivery_zone (zone_id, city, zone_description) VALUES
('Z001', '杭州市', '西湖区紫金港/三墩/申花片区（仅城西云仓 WH001 极速达覆盖）'),
('Z002', '杭州市', '上城区钱江新城/四季青核心片区（WH001 与 WH002 双仓交叉覆盖）'),
('Z003', '杭州市', '滨江区长河/奥体/浦沿片区（仅滨江云仓 WH002 覆盖，不支持冷冻品即时达）'),
('Z004', '杭州市', '临安区青山湖远郊片区（当前无任何云仓覆盖，用于演示 F09 地址超区拦截）');

INSERT INTO warehouse_coverage (warehouse_id, zone_id) VALUES
('WH001', 'Z001'),
('WH001', 'Z002'),
('WH002', 'Z002'),
('WH002', 'Z003');


-- ============================================================================
-- Step 2. 员工档案（覆盖第 1 章 1.3 节全部 9 类内部业务岗位，共 18 人）
-- ============================================================================

INSERT INTO employee (employee_id, employee_name, position, location_id) VALUES
-- 门店 ST001 员工
('EMP001', '林雅琴', '会籍业务员',     'ST001'),
('EMP002', '周子轩', '会籍业务员',     'ST001'),
('EMP003', '陈佳慧', '门店收银员',     'ST001'),
('EMP004', '王建国', '门店收银员',     'ST001'),
('EMP005', '赵敏华', '库存管理员',     'ST001'),
('EMP006', '孙浩然', '收货验收员',     'ST001'),
('EMP007', '许静雯', '售后专员',       'ST001'),
('EMP008', '沈宏远', '采购员',         'ST001'),
('EMP009', '顾思源', '采购员',         'ST001'),
('EMP010', '陆明哲', '运营经理',       'ST001'),
('EMP011', '韩天宇', '系统管理员',     'ST001'),
-- 城西云仓 WH001 员工
('EMP012', '张伟强', '云仓拣货出库员', 'WH001'),
('EMP013', '刘俊杰', '库存管理员',     'WH001'),
('EMP014', '黄晓峰', '收货验收员',     'WH001'),
('EMP015', '何欣怡', '售后专员',       'WH001'),
-- 滨江云仓 WH002 员工
('EMP016', '郑凯文', '云仓拣货出库员', 'WH002'),
('EMP017', '冯雪梅', '库存管理员',     'WH002'),
('EMP018', '邓志鹏', '收货验收员',     'WH002');


-- ============================================================================
-- Step 3. 会籍管理（办卡、续费历史、亲友卡绑定、过期会员）与非会员购买人
-- ============================================================================

-- M00001 陈明远（卓越会籍主卡 SC800001 + 配偶亲友卡 SC800002，将用于核心质量追溯演示）
CALL sp_open_membership(
    'M00001', '陈明远', '13857100001', 'SC800001',
    'ST001', 'EMP001', '卓越会籍', 'MP20260315001', 680.00, '2026-03-15 10:20:00'
);
CALL sp_add_family_card('SC800001', 'SC800002', '苏婉清', '配偶', '13857100002');

-- M00002 李泽宇（2025年首办普通会籍 -> 2026年续费升级卓越会籍，保留2个连续会籍周期与2笔缴费！）
CALL sp_open_membership(
    'M00002', '李泽宇', '13957100003', 'SC800003',
    'ST001', 'EMP001', '普通会籍', 'MP20250601001', 260.00, '2025-06-01 14:00:00'
);
CALL sp_renew_membership(
    'SC800003', 'ST001', 'EMP002', '卓越会籍', 'MP20260528001', 680.00, '2026-05-28 16:30:00'
);
CALL sp_add_family_card('SC800003', 'SC800004', '李建业', '父母', '13957100004');

-- M00003 王语嫣（普通会籍有效，主卡 SC800005 + 亲友卡 SC800006）
CALL sp_open_membership(
    'M00003', '王语嫣', '13757100005', 'SC800005',
    'ST001', 'EMP002', '普通会籍', 'MP20260810001', 260.00, '2026-08-10 11:15:00'
);
CALL sp_add_family_card('SC800005', 'SC800006', '张梦洁', '亲友', '13757100006');

-- M00004 赵子龙（普通会籍有效，主卡 SC800007，带一笔超过30天的历史订单供退货超期测试）
CALL sp_open_membership(
    'M00004', '赵子龙', '13657100007', 'SC800007',
    'ST001', 'EMP001', '普通会籍', 'MP20260901001', 260.00, '2026-09-01 09:45:00'
);

-- M00005 钱伟民（会籍已于 2026-10-31 过期且未续费，用于演示 R01 过期会籍门店结账被拦截！）
CALL sp_open_membership(
    'M00005', '钱伟民', '13557100008', 'SC800008',
    'ST001', 'EMP001', '普通会籍', 'MP20251101001', 260.00, '2025-11-01 15:10:00'
);
UPDATE member SET membership_status = '已过期' WHERE member_id = 'M00005';

-- M00006 宋佳音（普通会籍有效，主卡 SC800009）
CALL sp_open_membership(
    'M00006', '宋佳音', '15857100009', 'SC800009',
    'ST001', 'EMP002', '普通会籍', 'MP20261112001', 260.00, '2026-11-12 13:20:00'
);

-- 线上非会员购买人（3 人，课程原型设定非会员可按非会员价在 App 下单）
INSERT INTO guest_buyer (buyer_id, buyer_name, phone) VALUES
('G00001', '吴晓东', '18657110001'),
('G00002', '唐欣然', '18757110002'),
('G00003', '罗浩天', '18857110003');


-- ============================================================================
-- Step 4. 商品 SKU、生产厂商、供应商、供货品类、资质与供货协议
-- ============================================================================

INSERT INTO product_sku (
    sku_id, product_name, category, specification, storage_condition,
    shelf_life_days, member_price, non_member_price, online_saleable, member_only, reorder_threshold
) VALUES
-- 冷藏商品（重点演示：SKU00001 鲜牛奶、SKU00002 瑞士卷、SKU00003 澳洲谷饲眼肉牛排）
('SKU00001', 'Member''s Mark 娟姗鲜牛奶',       '乳品烘焙', '950ml*2瓶',   '冷藏', 15,  39.90,  45.90, 1, 0, 20),
('SKU00002', 'Member''s Mark 原味伯爵瑞士卷',   '乳品烘焙', '16片/1.08kg', '冷藏',  5,  59.80,  68.80, 1, 1, 15), -- 仅会员可购
('SKU00003', '澳洲进口冰鲜谷饲100天眼肉牛排',   '生鲜肉禽', '1.1kg/盒',    '冷藏', 21, 198.00, 228.00, 1, 0, 12),
('SKU00004', '山姆现烤美式脆皮烤鸡（仅门店售）', '生鲜肉禽', '1.15kg/只',   '冷藏',  1,  39.80,  39.80, 0, 1, 10), -- 不可线上销售
-- 冷冻商品（重点演示：WH002 无冷冻能力不能承接）
('SKU00005', 'Member''s Mark 黑虎虾仁（大号）', '冷冻食品', '1kg/袋',      '冷冻', 365, 119.00, 136.00, 1, 0, 15),
('SKU00006', '哈根达斯经典四合一冰淇淋家庭装',   '冷冻食品', '473ml*4杯',   '冷冻', 540, 168.00, 189.00, 1, 1, 10), -- 仅会员可购+冷冻
('SKU00007', 'Member''s Mark 芝士牛肉卷',       '冷冻食品', '1.08kg/6支',  '冷冻', 180,  79.90,  89.90, 1, 0, 15),
-- 常温商品
('SKU00008', 'Member''s Mark 有机东北五常大米', '粮油干货', '10kg/袋',     '常温', 365,  99.00, 115.00, 1, 0, 25),
('SKU00009', 'Member''s Mark 每日坚果礼盒',     '粮油干货', '750g/30小包', '常温', 270, 128.00, 145.00, 1, 0, 20),
('SKU00010', 'Member''s Mark 弱碱性天然矿泉水', '酒水饮料', '300ml*24瓶',  '常温', 365,  22.80,  26.80, 1, 0, 30),
('SKU00011', '飞天53度酱香型白酒（会员专享）',   '酒水饮料', '500ml/瓶',    '常温',1825,1499.00,1499.00, 1, 1,  8), -- 仅会员可购
('SKU00012', 'Member''s Mark 原生木浆抽纸',     '家居百货', '130抽*24包',  '常温',1095,  56.90,  65.90, 1, 0, 25);

-- 生产厂商（5 家，与签约供应商分离，还原第1章天健问询函真实供应链建模）
INSERT INTO manufacturer (manufacturer_id, manufacturer_name, production_license_no, origin) VALUES
('MFR001', '浙江千岛湖生态牧业乳品有限公司', 'SC10533012700881', '浙江省杭州市淳安县'),
('MFR002', '上海山姆中央烘焙食品厂有限公司', 'SC12431011502319', '上海市浦东新区'),
('MFR003', '澳洲JBS昆士兰加工厂(宁波分装)',  'SC11133021205602', '浙江省宁波市北仑保税区'),
('MFR004', '湛江国联水产海洋食品有限公司',   'SC12244080400195', '广东省湛江市吴川市'),
('MFR005', '五常市乔府大院现代农业有限公司', 'SC10123018403107', '黑龙江省哈尔滨市五常市');

-- 供应商（4 家：3 家已准入，1 家 SUP004 因冷链资质过期已“暂停合作”用于异常测试）
INSERT INTO supplier (supplier_id, supplier_name, credit_code, admission_status, settlement_method) VALUES
('SUP001', '华东牧鲜冷链供应链管理有限公司', '91330100MA27X8011A', '已准入',   '月结30天'),
('SUP002', '上海环球海产冻品贸易有限公司',   '91310115MA1K49228B', '已准入',   '月结60天'),
('SUP003', '浙江物产快消品集采股份有限公司', '91330000712569883C', '已准入',   '月结30天'),
('SUP004', '杭州恒温达生鲜配送有限公司',     '91330108MA2CC9104D', '暂停合作', '货到付款');

-- 供应商供货品类（1NF 拆分表）
INSERT INTO supplier_category (supplier_id, category) VALUES
('SUP001', '乳品烘焙'),
('SUP001', '生鲜肉禽'),
('SUP002', '冷冻食品'),
('SUP002', '生鲜肉禽'),
('SUP003', '粮油干货'),
('SUP003', '酒水饮料'),
('SUP003', '家居百货'),
('SUP004', '乳品烘焙');

-- 供应商资质（SUP001~003 资质审核通过且在有效期内；SUP004 资质已于 2026-10-01 过期）
INSERT INTO supplier_qualification (qualification_id, supplier_id, certificate_type, valid_until, review_result) VALUES
('QUAL001', 'SUP001', '营业执照',         '2032-12-31', '审核通过'),
('QUAL002', 'SUP001', '食品经营许可证',   '2028-06-30', '审核通过'),
('QUAL003', 'SUP001', '冷链运输资质',     '2027-12-31', '审核通过'),
('QUAL004', 'SUP002', '食品经营许可证',   '2028-09-30', '审核通过'),
('QUAL005', 'SUP002', '进口报关检疫证',   '2027-08-31', '审核通过'),
('QUAL006', 'SUP003', '营业执照',         '2035-01-01', '审核通过'),
('QUAL007', 'SUP003', '食品经营许可证',   '2029-03-31', '审核通过'),
('QUAL008', 'SUP004', '冷链运输资质',     '2026-10-01', '审核通过');

-- 供货协议（含 SUP001 对 SKU00001 的 2025 年度旧约 + 2026 年度无重叠续签约！）
INSERT INTO supply_agreement (supplier_id, sku_id, effective_date, termination_date) VALUES
('SUP001', 'SKU00001', '2025-01-01', '2025-12-31'), -- 历史首签协议
('SUP001', 'SKU00001', '2026-01-01', '2027-12-31'), -- 续签生效协议（与上条不重叠）
('SUP001', 'SKU00002', '2026-01-01', '2027-12-31'),
('SUP001', 'SKU00003', '2026-01-01', '2027-12-31'),
('SUP001', 'SKU00004', '2026-01-01', '2027-12-31'),
('SUP002', 'SKU00005', '2026-01-01', '2027-12-31'),
('SUP002', 'SKU00006', '2026-01-01', '2027-12-31'),
('SUP002', 'SKU00007', '2026-01-01', NULL),         -- 长期有效协议
('SUP003', 'SKU00008', '2026-01-01', '2027-12-31'),
('SUP003', 'SKU00009', '2026-01-01', '2027-12-31'),
('SUP003', 'SKU00010', '2026-01-01', '2027-12-31'),
('SUP003', 'SKU00011', '2026-01-01', '2027-12-31'),
('SUP003', 'SKU00012', '2026-01-01', NULL);


-- ============================================================================
-- Step 5. 采购下单与分批到货验收入库（含补货提醒触发、分批验收、部分温控异常拒收）
-- ============================================================================

-- 5.1 先为历史 10 月订单准备一批五常大米初期采购入库（门店 ST001）
INSERT INTO purchase_order (po_no, supplier_id, target_location_id, purchaser_id, ordered_at, po_status) VALUES
('PO2026101501', 'SUP003', 'ST001', 'EMP008', '2026-10-15 09:00:00', '已下单');
INSERT INTO purchase_order_item (po_no, line_no, sku_id, order_qty) VALUES
('PO2026101501', 1, 'SKU00008', 60),
('PO2026101501', 2, 'SKU00010', 80);

SET @poi_oct_rice  = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026101501' AND line_no = 1);
SET @poi_oct_water = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026101501' AND line_no = 2);

CALL sp_receive_goods(
    'GR2026101601', 'PO2026101501', 'ST001', 'EMP006',
    JSON_ARRAY(
        JSON_OBJECT(
            'line_no', 1, 'po_item_id', @poi_oct_rice, 'supplier_lot_no', 'QF-20261010-01',
            'received_qty', 60, 'measured_storage_condition', '常温', 'line_result', '合格',
            'batch_no', 'B20261010_RICE_01', 'manufacturer_id', 'MFR005',
            'production_date', '2026-10-10', 'expiry_date', '2027-10-09'
        ),
        JSON_OBJECT(
            'line_no', 2, 'po_item_id', @poi_oct_water, 'supplier_lot_no', 'WT-20261005-01',
            'received_qty', 80, 'measured_storage_condition', '常温', 'line_result', '合格',
            'batch_no', 'B20261005_WATER_01', 'manufacturer_id', 'MFR001',
            'production_date', '2026-10-05', 'expiry_date', '2027-10-04'
        )
    ),
    '2026-10-16 10:30:00'
);

-- 5.2 2026-12-01 扫描库存可售量，自动生成首批补货提醒（F18），采购员确认部分提醒转为采购单
CALL sp_generate_replenishment_alerts('2026-12-01 08:00:00');

-- (A) 门店 ST001 冷藏生鲜采购单 PO2026120101（演示【同一采购单分 2 次到货验收 + 温控异常拒收】！）
INSERT INTO purchase_order (po_no, supplier_id, target_location_id, purchaser_id, ordered_at, po_status) VALUES
('PO2026120101', 'SUP001', 'ST001', 'EMP008', '2026-12-01 09:30:00', '已下单');
INSERT INTO purchase_order_item (po_no, line_no, sku_id, order_qty) VALUES
('PO2026120101', 1, 'SKU00001', 60), -- 娟姗鲜牛奶 采购60件
('PO2026120101', 2, 'SKU00002', 40), -- 伯爵瑞士卷 采购40件
('PO2026120101', 3, 'SKU00003', 30), -- 澳洲眼肉牛排 采购30件
('PO2026120101', 4, 'SKU00004', 25); -- 现烤脆皮烤鸡 采购25件

-- 将门店对应 SKU 的补货提醒关联至 PO2026120101
UPDATE replenishment_alert
SET alert_status = '已转采购', po_no = 'PO2026120101'
WHERE location_id = 'ST001' AND sku_id IN ('SKU00001', 'SKU00002', 'SKU00003', 'SKU00004');

SET @poi_st_milk  = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120101' AND line_no = 1);
SET @poi_st_cake  = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120101' AND line_no = 2);
SET @poi_st_steak = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120101' AND line_no = 3);
SET @poi_st_roast = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120101' AND line_no = 4);

-- 第一次到货验收 GR2026120101：
--   - 鲜牛奶到货 40 件合格（建档核心追溯批次 B20261201_MILK_A）；另有 10 件因车厢温度偏高“温控异常”当场【拒收】！
--   - 瑞士卷 40 件合格、牛排 30 件合格、烤鸡 25 件合格。此时采购单自动变为“部分收货”（鲜牛奶已收40/待收20）！
CALL sp_receive_goods(
    'GR2026120101', 'PO2026120101', 'ST001', 'EMP006',
    JSON_ARRAY(
        JSON_OBJECT(
            'line_no', 1, 'po_item_id', @poi_st_milk, 'supplier_lot_no', 'QDH-261201-M1',
            'received_qty', 40, 'measured_storage_condition', '冷藏', 'line_result', '合格',
            'batch_no', 'B20261201_MILK_A', 'manufacturer_id', 'MFR001',
            'production_date', '2026-12-01', 'expiry_date', '2026-12-16'
        ),
        JSON_OBJECT(
            'line_no', 2, 'po_item_id', @poi_st_milk, 'supplier_lot_no', 'QDH-261201-M1-ERR',
            'received_qty', 10, 'measured_storage_condition', '温控异常', 'line_result', '拒收',
            'batch_no', NULL, 'manufacturer_id', NULL, 'production_date', NULL, 'expiry_date', NULL
        ),
        JSON_OBJECT(
            'line_no', 3, 'po_item_id', @poi_st_cake, 'supplier_lot_no', 'SHB-261204-C1',
            'received_qty', 40, 'measured_storage_condition', '冷藏', 'line_result', '合格',
            'batch_no', 'B20261204_CAKE_01', 'manufacturer_id', 'MFR002',
            'production_date', '2026-12-04', 'expiry_date', '2026-12-12'
        ),
        JSON_OBJECT(
            'line_no', 4, 'po_item_id', @poi_st_steak, 'supplier_lot_no', 'JBS-261128-S1',
            'received_qty', 30, 'measured_storage_condition', '冷藏', 'line_result', '合格',
            'batch_no', 'B20261128_STEAK_01', 'manufacturer_id', 'MFR003',
            'production_date', '2026-11-28', 'expiry_date', '2026-12-19'
        ),
        JSON_OBJECT(
            'line_no', 5, 'po_item_id', @poi_st_roast, 'supplier_lot_no', 'SAM-261208-R1',
            'received_qty', 25, 'measured_storage_condition', '冷藏', 'line_result', '合格',
            'batch_no', 'B20261208_ROAST_01', 'manufacturer_id', 'MFR002',
            'production_date', '2026-12-08', 'expiry_date', '2026-12-10'
        )
    ),
    '2026-12-01 15:20:00'
);

-- 第二次补交到货验收 GR2026120301：供应商补发剩余 20 件鲜牛奶（新批次 B20261203_MILK_B），采购单自动变为“已完成”！
CALL sp_receive_goods(
    'GR2026120301', 'PO2026120101', 'ST001', 'EMP006',
    JSON_ARRAY(
        JSON_OBJECT(
            'line_no', 1, 'po_item_id', @poi_st_milk, 'supplier_lot_no', 'QDH-261203-M2',
            'received_qty', 20, 'measured_storage_condition', '冷藏', 'line_result', '合格',
            'batch_no', 'B20261203_MILK_B', 'manufacturer_id', 'MFR001',
            'production_date', '2026-12-03', 'expiry_date', '2026-12-18'
        )
    ),
    '2026-12-03 11:00:00'
);

-- (B) 城西云仓 WH001 采购入库（含同一问题追溯批次 B20261201_MILK_A 仅进 3 件 + 新批次 B20261203_MILK_B 进 25 件，以触发线上 FEFO 跨两批次凑单！）
INSERT INTO purchase_order (po_no, supplier_id, target_location_id, purchaser_id, ordered_at, po_status) VALUES
('PO2026120102', 'SUP001', 'WH001', 'EMP008', '2026-12-01 10:00:00', '已下单'),
('PO2026120103', 'SUP002', 'WH001', 'EMP009', '2026-12-01 10:15:00', '已下单'),
('PO2026120104', 'SUP003', 'WH001', 'EMP009', '2026-12-01 10:30:00', '已下单');

INSERT INTO purchase_order_item (po_no, line_no, sku_id, order_qty) VALUES
('PO2026120102', 1, 'SKU00001', 28), -- 鲜牛奶 28件（分3+25两批到）
('PO2026120102', 2, 'SKU00002', 25), -- 瑞士卷 25件
('PO2026120102', 3, 'SKU00003', 20), -- 牛排 20件
('PO2026120103', 1, 'SKU00005', 30), -- 冷冻黑虎虾仁 30件
('PO2026120103', 2, 'SKU00006', 20), -- 冷冻哈根达斯 20件
('PO2026120103', 3, 'SKU00007', 25), -- 冷冻牛肉卷 25件
('PO2026120104', 1, 'SKU00008', 40), -- 五常大米 40件
('PO2026120104', 2, 'SKU00009', 35), -- 每日坚果 35件
('PO2026120104', 3, 'SKU00011',  1); -- 飞天白酒 仅进【1瓶】！（专门留作“并发抢最后一件”测试！）

UPDATE replenishment_alert
SET alert_status = '已转采购', po_no = 'PO2026120102'
WHERE location_id = 'WH001' AND sku_id IN ('SKU00001', 'SKU00002', 'SKU00003');

SET @poi_wh1_milk  = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120102' AND line_no = 1);
SET @poi_wh1_cake  = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120102' AND line_no = 2);
SET @poi_wh1_steak = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120102' AND line_no = 3);
SET @poi_wh1_shrmp = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120103' AND line_no = 1);
SET @poi_wh1_ice   = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120103' AND line_no = 2);
SET @poi_wh1_roll  = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120103' AND line_no = 3);
SET @poi_wh1_rice  = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120104' AND line_no = 1);
SET @poi_wh1_nut   = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120104' AND line_no = 2);
SET @poi_wh1_wine  = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120104' AND line_no = 3);

CALL sp_receive_goods(
    'GR2026120201', 'PO2026120102', 'WH001', 'EMP014',
    JSON_ARRAY(
        JSON_OBJECT(
            'line_no', 1, 'po_item_id', @poi_wh1_milk, 'supplier_lot_no', 'QDH-261201-M1',
            'received_qty', 3, 'measured_storage_condition', '冷藏', 'line_result', '合格',
            'batch_no', 'B20261201_MILK_A', 'manufacturer_id', 'MFR001',
            'production_date', '2026-12-01', 'expiry_date', '2026-12-16'
        ),
        JSON_OBJECT(
            'line_no', 2, 'po_item_id', @poi_wh1_milk, 'supplier_lot_no', 'QDH-261203-M2',
            'received_qty', 25, 'measured_storage_condition', '冷藏', 'line_result', '合格',
            'batch_no', 'B20261203_MILK_B', 'manufacturer_id', 'MFR001',
            'production_date', '2026-12-03', 'expiry_date', '2026-12-18'
        ),
        JSON_OBJECT(
            'line_no', 3, 'po_item_id', @poi_wh1_cake, 'supplier_lot_no', 'SHB-261204-C1',
            'received_qty', 25, 'measured_storage_condition', '冷藏', 'line_result', '合格',
            'batch_no', 'B20261204_CAKE_01', 'manufacturer_id', 'MFR002',
            'production_date', '2026-12-04', 'expiry_date', '2026-12-12'
        ),
        JSON_OBJECT(
            'line_no', 4, 'po_item_id', @poi_wh1_steak, 'supplier_lot_no', 'JBS-261128-S1',
            'received_qty', 20, 'measured_storage_condition', '冷藏', 'line_result', '合格',
            'batch_no', 'B20261128_STEAK_01', 'manufacturer_id', 'MFR003',
            'production_date', '2026-11-28', 'expiry_date', '2026-12-19'
        )
    ),
    '2026-12-03 14:00:00'
);

CALL sp_receive_goods(
    'GR2026120202', 'PO2026120103', 'WH001', 'EMP014',
    JSON_ARRAY(
        JSON_OBJECT(
            'line_no', 1, 'po_item_id', @poi_wh1_shrmp, 'supplier_lot_no', 'GL-261115-SH1',
            'received_qty', 30, 'measured_storage_condition', '冷冻', 'line_result', '合格',
            'batch_no', 'B20261115_SHRIMP_01', 'manufacturer_id', 'MFR004',
            'production_date', '2026-11-15', 'expiry_date', '2027-11-14'
        ),
        JSON_OBJECT(
            'line_no', 2, 'po_item_id', @poi_wh1_ice, 'supplier_lot_no', 'HD-261020-IC1',
            'received_qty', 20, 'measured_storage_condition', '冷冻', 'line_result', '合格',
            'batch_no', 'B20261020_ICECREAM_01', 'manufacturer_id', 'MFR002',
            'production_date', '2026-10-20', 'expiry_date', '2028-04-12'
        ),
        JSON_OBJECT(
            'line_no', 3, 'po_item_id', @poi_wh1_roll, 'supplier_lot_no', 'SHB-261120-BR1',
            'received_qty', 25, 'measured_storage_condition', '冷冻', 'line_result', '合格',
            'batch_no', 'B20261120_BEEFROLL_01', 'manufacturer_id', 'MFR002',
            'production_date', '2026-11-20', 'expiry_date', '2027-05-19'
        )
    ),
    '2026-12-02 16:00:00'
);

CALL sp_receive_goods(
    'GR2026120203', 'PO2026120104', 'WH001', 'EMP014',
    JSON_ARRAY(
        JSON_OBJECT(
            'line_no', 1, 'po_item_id', @poi_wh1_rice, 'supplier_lot_no', 'QF-20261010-01',
            'received_qty', 40, 'measured_storage_condition', '常温', 'line_result', '合格',
            'batch_no', 'B20261010_RICE_01', 'manufacturer_id', 'MFR005',
            'production_date', '2026-10-10', 'expiry_date', '2027-10-09'
        ),
        JSON_OBJECT(
            'line_no', 2, 'po_item_id', @poi_wh1_nut, 'supplier_lot_no', 'NUT-261101-N1',
            'received_qty', 35, 'measured_storage_condition', '常温', 'line_result', '合格',
            'batch_no', 'B20261101_NUTS_01', 'manufacturer_id', 'MFR005',
            'production_date', '2026-11-01', 'expiry_date', '2027-07-29'
        ),
        JSON_OBJECT(
            'line_no', 3, 'po_item_id', @poi_wh1_wine, 'supplier_lot_no', 'MT-260901-W1',
            'received_qty', 1, 'measured_storage_condition', '常温', 'line_result', '合格',
            'batch_no', 'B20260901_WINE_01', 'manufacturer_id', 'MFR005',
            'production_date', '2026-09-01', 'expiry_date', '2031-08-31'
        )
    ),
    '2026-12-02 17:00:00'
);

-- (C) 滨江云仓 WH002 采购入库（仅常温与冷藏品，不含冷冻品）
INSERT INTO purchase_order (po_no, supplier_id, target_location_id, purchaser_id, ordered_at, po_status) VALUES
('PO2026120201', 'SUP001', 'WH002', 'EMP008', '2026-12-02 09:00:00', '已下单'),
('PO2026120202', 'SUP003', 'WH002', 'EMP009', '2026-12-02 09:20:00', '已下单');

INSERT INTO purchase_order_item (po_no, line_no, sku_id, order_qty) VALUES
('PO2026120201', 1, 'SKU00001', 35),
('PO2026120202', 1, 'SKU00009', 30),
('PO2026120202', 2, 'SKU00010', 50),
('PO2026120202', 3, 'SKU00012', 40);

SET @poi_wh2_milk  = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120201' AND line_no = 1);
SET @poi_wh2_nut   = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120202' AND line_no = 1);
SET @poi_wh2_water = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120202' AND line_no = 2);
SET @poi_wh2_paper = (SELECT po_item_id FROM purchase_order_item WHERE po_no = 'PO2026120202' AND line_no = 3);

CALL sp_receive_goods(
    'GR2026120302', 'PO2026120201', 'WH002', 'EMP018',
    JSON_ARRAY(
        JSON_OBJECT(
            'line_no', 1, 'po_item_id', @poi_wh2_milk, 'supplier_lot_no', 'QDH-261203-M2',
            'received_qty', 35, 'measured_storage_condition', '冷藏', 'line_result', '合格',
            'batch_no', 'B20261203_MILK_B', 'manufacturer_id', 'MFR001',
            'production_date', '2026-12-03', 'expiry_date', '2026-12-18'
        )
    ),
    '2026-12-03 15:00:00'
);

CALL sp_receive_goods(
    'GR2026120303', 'PO2026120202', 'WH002', 'EMP018',
    JSON_ARRAY(
        JSON_OBJECT(
            'line_no', 1, 'po_item_id', @poi_wh2_nut, 'supplier_lot_no', 'NUT-261101-N1',
            'received_qty', 30, 'measured_storage_condition', '常温', 'line_result', '合格',
            'batch_no', 'B20261101_NUTS_01', 'manufacturer_id', 'MFR005',
            'production_date', '2026-11-01', 'expiry_date', '2027-07-29'
        ),
        JSON_OBJECT(
            'line_no', 2, 'po_item_id', @poi_wh2_water, 'supplier_lot_no', 'WT-20261005-01',
            'received_qty', 50, 'measured_storage_condition', '常温', 'line_result', '合格',
            'batch_no', 'B20261005_WATER_01', 'manufacturer_id', 'MFR001',
            'production_date', '2026-10-05', 'expiry_date', '2027-10-04'
        ),
        JSON_OBJECT(
            'line_no', 3, 'po_item_id', @poi_wh2_paper, 'supplier_lot_no', 'PP-260920-P1',
            'received_qty', 40, 'measured_storage_condition', '常温', 'line_result', '合格',
            'batch_no', 'B20260920_PAPER_01', 'manufacturer_id', 'MFR005',
            'production_date', '2026-09-20', 'expiry_date', '2029-09-19'
        )
    ),
    '2026-12-03 16:00:00'
);


-- ============================================================================
-- Step 6. 线下门店销售与线上云仓履约全场景订单（共 8 笔订单）
-- ============================================================================

-- [订单 1] 历史门店订单 SO202610200001（M00004 赵子龙于 2026-10-20 购买，已超 30 天，用于退货超期拦截验证）
CALL sp_store_checkout(
    'SO202610200001', 'ST001', 'SC800007', 'EMP003',
    'PAY202610200001', '微信支付',
    JSON_ARRAY(
        JSON_OBJECT(
            'line_no', 1, 'sku_id', 'SKU00008', 'qty', 2,
            'batches', JSON_ARRAY(JSON_OBJECT('batch_no', 'B20261010_RICE_01', 'sold_qty', 2))
        )
    ),
    '2026-10-20 11:30:00'
);

-- [订单 2] 核心演示链 · 线下门店订单 SO202612040001：
--         主卡会员陈明远（SC800001）在门店购买：目标批次鲜牛奶 B20261201_MILK_A × 2 + 瑞士卷 × 1 + 现烤烤鸡 × 1
CALL sp_store_checkout(
    'SO202612040001', 'ST001', 'SC800001', 'EMP003',
    'PAY202612040001', '微信支付',
    JSON_ARRAY(
        JSON_OBJECT(
            'line_no', 1, 'sku_id', 'SKU00001', 'qty', 2,
            'batches', JSON_ARRAY(JSON_OBJECT('batch_no', 'B20261201_MILK_A', 'sold_qty', 2))
        ),
        JSON_OBJECT(
            'line_no', 2, 'sku_id', 'SKU00002', 'qty', 1,
            'batches', JSON_ARRAY(JSON_OBJECT('batch_no', 'B20261204_CAKE_01', 'sold_qty', 1))
        ),
        JSON_OBJECT(
            'line_no', 3, 'sku_id', 'SKU00004', 'qty', 1,
            'batches', JSON_ARRAY(JSON_OBJECT('batch_no', 'B20261208_ROAST_01', 'sold_qty', 1))
        )
    ),
    '2026-12-04 18:15:00'
);

-- [订单 3] 线下门店多批次凑单 SO202612050001：
--         李泽宇主卡（SC800003）在门店购买鲜牛奶 3 件（货架上拿了旧批次 A 1件 + 新批次 B 2件）+ 牛排 1 件
CALL sp_store_checkout(
    'SO202612050001', 'ST001', 'SC800003', 'EMP004',
    'PAY202612050001', '支付宝',
    JSON_ARRAY(
        JSON_OBJECT(
            'line_no', 1, 'sku_id', 'SKU00001', 'qty', 3,
            'batches', JSON_ARRAY(
                JSON_OBJECT('batch_no', 'B20261201_MILK_A', 'sold_qty', 1),
                JSON_OBJECT('batch_no', 'B20261203_MILK_B', 'sold_qty', 2)
            )
        ),
        JSON_OBJECT(
            'line_no', 2, 'sku_id', 'SKU00003', 'qty', 1,
            'batches', JSON_ARRAY(JSON_OBJECT('batch_no', 'B20261128_STEAK_01', 'sold_qty', 1))
        )
    ),
    '2026-12-05 10:40:00'
);

-- [订单 4] 核心演示链 · 线上亲友卡多批次 FEFO 凑单 SO202612050002：
--         同一会籍 M00001 下的配偶亲友卡苏婉清（SC800002）在 Z001 片区线上下单：
--         购买鲜牛奶 5 件 + 冷冻黑虎虾仁 2 件（满99免运费）！
--         系统自动选仓 WH001，且因 WH001 中 B20261201_MILK_A 仅有 3 件，FEFO 自动拆分为：
--         B20261201_MILK_A 预占 3 件 + B20261203_MILK_B 预占 2 件！随后完成支付、拣货出库与配送送达！
CALL sp_online_place_order(
    'SO202612050002', 'SC800002', NULL, 'Z001',
    '杭州市西湖区紫金港路浙大紫金文苑12幢1502室',
    JSON_ARRAY(
        JSON_OBJECT('line_no', 1, 'sku_id', 'SKU00001', 'qty', 5),
        JSON_OBJECT('line_no', 2, 'sku_id', 'SKU00005', 'qty', 2)
    ),
    '2026-12-05 11:20:00',
    @wh_out_4
);
CALL sp_online_pay('SO202612050002', 'PAY202612050002', '微信支付', '2026-12-05 11:21:10');
CALL sp_online_pick_and_ship(
    'SO202612050002', 'EMP012', 'DL202612050002',
    '山姆极速达专送', '骑手陈飞(D101)', '2026-12-05 11:38:00'
);
CALL sp_confirm_delivery('SO202612050002', '2026-12-05 12:05:00');

-- [订单 5] 线上非会员订单 SO202612060001（套用非会员价 + 15元运费，在滨江 Z003 由 WH002 履约并完成送达）
CALL sp_online_place_order(
    'SO202612060001', NULL, 'G00001', 'Z003',
    '杭州市滨江区长河街道网商路699号3号楼8层',
    JSON_ARRAY(
        JSON_OBJECT('line_no', 1, 'sku_id', 'SKU00009', 'qty', 2), -- 非会员价 145.00 * 2
        JSON_OBJECT('line_no', 2, 'sku_id', 'SKU00012', 'qty', 1)  -- 非会员价 65.90 * 1
    ),
    '2026-12-06 14:10:00',
    @wh_out_5
);
CALL sp_online_pay('SO202612060001', 'PAY202612060001', '支付宝', '2026-12-06 14:11:00');
CALL sp_online_pick_and_ship(
    'SO202612060001', 'EMP016', 'DL202612060001',
    '达达快送', '骑手周强(D205)', '2026-12-06 14:25:00'
);
CALL sp_confirm_delivery('SO202612060001', '2026-12-06 14:52:00');

-- [订单 6] 线上双仓覆盖区智能选仓订单 SO202612060002：
--         在双仓共覆盖区域 Z002 购买含冷冻品（哈根达斯 SKU00006），WH002 无冷冻能力被自动排除，精准锁定 WH001！
--         目前处于“已出库 / 配送中”状态，展示在途配送单。
CALL sp_online_place_order(
    'SO202612060002', 'SC800005', NULL, 'Z002',
    '杭州市上城区钱江新城富春路701号万象城悦府5幢2201',
    JSON_ARRAY(
        JSON_OBJECT('line_no', 1, 'sku_id', 'SKU00006', 'qty', 1),
        JSON_OBJECT('line_no', 2, 'sku_id', 'SKU00009', 'qty', 1)
    ),
    '2026-12-06 16:00:00',
    @wh_out_6
);
CALL sp_online_pay('SO202612060002', 'PAY202612060002', '银联云闪付', '2026-12-06 16:01:30');
CALL sp_online_pick_and_ship(
    'SO202612060002', 'EMP012', 'DL202612060002',
    '顺丰同城', '骑手马亮(D109)', '2026-12-06 16:20:00'
);

-- [订单 7] 线上出库前取消订单 SO202612070001（演示 F14 / R07：支付后出库前取消，预占释放为“已释放”，实物在库量分毫未减！）
CALL sp_online_place_order(
    'SO202612070001', 'SC800006', NULL, 'Z001',
    '杭州市西湖区三墩镇振华路西城纪公寓3幢904',
    JSON_ARRAY(
        JSON_OBJECT('line_no', 1, 'sku_id', 'SKU00003', 'qty', 2)
    ),
    '2026-12-07 09:30:00',
    @wh_out_7
);
CALL sp_online_pay('SO202612070001', 'PAY202612070001', '微信支付', '2026-12-07 09:31:00');
CALL sp_online_cancel_order('SO202612070001', '2026-12-07 09:40:00');

-- [订单 8] 当前实时持有“有效”预占量的线上已支付待拣货订单 SO202612080001（用于在 v_batch_inventory_available 中直观看到 reserved_qty > 0！）
CALL sp_online_place_order(
    'SO202612080001', 'SC800009', NULL, 'Z001',
    '杭州市西湖区申花路剑桥公社B座1103',
    JSON_ARRAY(
        JSON_OBJECT('line_no', 1, 'sku_id', 'SKU00002', 'qty', 3),
        JSON_OBJECT('line_no', 2, 'sku_id', 'SKU00007', 'qty', 2)
    ),
    '2026-12-08 10:15:00',
    @wh_out_8
);
CALL sp_online_pay('SO202612080001', 'PAY202612080001', '微信支付', '2026-12-08 10:16:00');


-- ============================================================================
-- Step 7. 库存盘点盘亏与日常报损调整（覆盖 stock_adjustment 与 ledger_src_adjustment）
-- ============================================================================

-- 7.1 门店库存管理员赵敏华（EMP005）日常巡检发现 1 盒瑞士卷包装挤压破损，执行日常报损（-1）
CALL sp_stock_adjustment(
    'ADJ2026120601', 'ST001', 'EMP005', '日常报损',
    '冷藏柜陈列巡检发现1盒瑞士卷外盒破裂，执行下架报损',
    JSON_ARRAY(JSON_OBJECT('batch_no', 'B20261204_CAKE_01', 'change_qty', -1)),
    '2026-12-06 20:00:00'
);

-- 7.2 城西云仓管理员刘俊杰（EMP013）周度盘点发现五常大米账面少 1 袋，执行盘点盘盈（+1）
CALL sp_stock_adjustment(
    'ADJ2026120701', 'WH001', 'EMP013', '盘点盘盈',
    '周度动碰盘点复核：五常大米货架实盘多出1袋，入账盘盈调整',
    JSON_ARRAY(JSON_OBJECT('batch_no', 'B20261010_RICE_01', 'change_qty', 1)),
    '2026-12-07 21:30:00'
);


-- ============================================================================
-- Step 8. 退货、质检处置与原路退款分摊（覆盖线上退货、线下退货、驳回与报损双流水）
-- ============================================================================

-- [退货 1] 线下门店质量问题单品退货（报损销毁）：
--          主卡会员陈明远对门店订单 SO202612040001 中的鲜牛奶批次 B20261201_MILK_A 退回 1 件（口感微酸质量问题）
--          收银员 EMP003 现场查验通过 -> 判定“质量问题 / 报损销毁” -> 驻店售后专员 EMP007 执行原路退款 39.90 元！
--          产生一对流水（退货入库 +1、退货报损 -1），可售库存净增 0，原订单因仍有其余未退商品恢复为“已完成”！
SET @alloc_so2_milk = (
    SELECT sba.allocation_id
    FROM sales_batch_allocation AS sba
    JOIN batch_inventory AS bi ON bi.stock_item_id = sba.stock_item_id
    WHERE sba.order_no = 'SO202612040001' AND sba.line_no = 1 AND bi.batch_no = 'B20261201_MILK_A'
);

CALL sp_apply_return(
    'RO202612060001', 'SO202612040001', 'ST001',
    '到店反映其中1组娟姗鲜牛奶开封后口感异常，申请单品退货',
    JSON_ARRAY(JSON_OBJECT('return_line_no', 1, 'allocation_id', @alloc_so2_milk, 'requested_qty', 1)),
    '2026-12-06 11:00:00'
);
CALL sp_store_inspect_return(
    'RO202612060001', 'ST001', 'EMP003', '通过', NULL,
    JSON_ARRAY(
        JSON_OBJECT(
            'return_line_no', 1, 'approved_qty', 1,
            'qc_result', '质量问题', 'disposal_method', '报损销毁'
        )
    ),
    '2026-12-06 11:05:00'
);
CALL sp_refund_return(
    'RF202612060001', 'RO202612060001', 'PAY202612040001', 'EMP007', '2026-12-06 11:08:00'
);

-- [退货 2] 线上非会员单品完好退货（重新入库）：
--          非会员吴晓东对线上订单 SO202612060001 中的原生木浆抽纸（行2）申请退货 1 件（买多了未拆封）
--          云仓售后专员 EMP015 线上审核通过 -> 退回滨江云仓 WH002 签收质检“完好可售 / 重新入库” -> 退款 65.90 元！
SET @alloc_so5_paper = (
    SELECT allocation_id FROM sales_batch_allocation
    WHERE order_no = 'SO202612060001' AND line_no = 2
);

CALL sp_apply_return(
    'RO202612070001', 'SO202612060001', NULL,
    '家庭囤货买多了，抽纸整提塑封未拆完好无损，申请七天无理由退货',
    JSON_ARRAY(JSON_OBJECT('return_line_no', 1, 'allocation_id', @alloc_so5_paper, 'requested_qty', 1)),
    '2026-12-07 10:00:00'
);
CALL sp_review_return('RO202612070001', 'EMP015', '通过', NULL);
CALL sp_receive_return_qc('RO202612070001', 'WH002', 'EMP018', NULL, '2026-12-07 15:25:00');
CALL sp_receive_return_qc(
    'RO202612070001', 'WH002', 'EMP018',
    JSON_ARRAY(
        JSON_OBJECT(
            'return_line_no', 1, 'approved_qty', 1,
            'qc_result', '完好可售', 'disposal_method', '重新入库'
        )
    ),
    '2026-12-07 15:30:00'
);
CALL sp_refund_return(
    'RF202612070001', 'RO202612070001', 'PAY202612060001', 'EMP015', '2026-12-07 15:45:00'
);

-- [退货 3] 线上退货审核驳回案例（R11 留存驳回原因）：
--          亲友卡苏婉清对线上订单 SO202612050002 中黑虎虾仁申请无理由退货，因生鲜冻品不支持无质量问题无理由退货被驳回
SET @alloc_so4_shrimp = (
    SELECT allocation_id FROM sales_batch_allocation
    WHERE order_no = 'SO202612050002' AND line_no = 2
);

CALL sp_apply_return(
    'RO202612070002', 'SO202612050002', NULL,
    '冰箱放不下，申请个人原因无理由退回冷冻虾仁',
    JSON_ARRAY(JSON_OBJECT('return_line_no', 1, 'allocation_id', @alloc_so4_shrimp, 'requested_qty', 1)),
    '2026-12-07 16:00:00'
);
CALL sp_review_return(
    'RO202612070002', 'EMP015', '驳回',
    '依据《山姆会员商店售后规则》，冷冻生鲜食品无质量问题不支持个人原因无理由退货'
);

-- ============================================================================
-- 04_seed_data.sql 结束（40 张基础表均已有真实业务数据覆盖）
-- ============================================================================
