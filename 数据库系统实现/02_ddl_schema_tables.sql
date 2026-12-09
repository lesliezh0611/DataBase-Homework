-- ============================================================================
-- 浙江大学《分布式文件系统及数据库技术》第一次大作业 · 第4章 数据库系统实现
-- 业务场景：山姆中国仓储式会员商超运营数据库（原型：1个城市、1个门店、2个云仓）
-- 脚本名称：02_ddl_schema_tables.sql
-- 目标 DBMS：MySQL 8.0+ (InnoDB / utf8mb4 / utf8mb4_0900_ai_ci)
-- 说明：严格对照《第3章-逻辑结构设计.md》3.2节与《数据库模式图.svg》，
--       按外键依赖拓扑顺序创建全部 40 张基础表（6 大业务主题）及 20 条二级索引。
--       第一层约束：PK、UNIQUE NOT NULL (AK)、FK (ON DELETE/UPDATE RESTRICT)
--       第二层约束：表内确定性 CHECK（C08 身份 XOR、渠道字段一致性、非负/正数、日期区间等）
-- ============================================================================

SET NAMES utf8mb4;

DROP DATABASE IF EXISTS sams_ops;
CREATE DATABASE sams_ops
    DEFAULT CHARACTER SET utf8mb4
    DEFAULT COLLATE utf8mb4_0900_ai_ci;

USE sams_ops;

-- ============================================================================
-- 主题一：地点与会籍（8 张表）
-- 拓扑顺序：1.inventory_location -> 2.store / 3.cloud_warehouse -> 4.employee
--           -> 5.member -> 6.member_card -> 7.membership_payment -> 8.membership_period
-- ============================================================================

-- 1. 库存地点（ISA 超类父表：门店与云仓全覆盖且互斥）
CREATE TABLE inventory_location (
    location_id       VARCHAR(16)  NOT NULL COMMENT '地点编号（PK，如 ST001 门店、WH001 云仓）',
    location_name     VARCHAR(60)  NOT NULL COMMENT '地点名称',
    address           VARCHAR(200) NOT NULL COMMENT '详细地址',
    storage_condition VARCHAR(30)  NOT NULL COMMENT '具备的存储条件能力（常温 / 常温/冷藏 / 常温/冷藏/冷冻）',
    CONSTRAINT pk_inventory_location PRIMARY KEY (location_id),
    CONSTRAINT chk_inv_loc_storage CHECK (
        storage_condition IN ('常温', '常温/冷藏', '常温/冷藏/冷冻')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '库存地点（ISA父表）';

-- 2. 门店（ISA 子表：共享库存地点主键，专司线下收银与会籍受理）
CREATE TABLE store (
    location_id    VARCHAR(16) NOT NULL COMMENT '地点编号（PK+FK，引用库存地点）',
    business_hours VARCHAR(40) NOT NULL COMMENT '营业时间（如 08:00-22:00）',
    stock_capacity INT         NOT NULL COMMENT '库存上限（件）',
    CONSTRAINT pk_store PRIMARY KEY (location_id),
    CONSTRAINT fk_store_location FOREIGN KEY (location_id)
        REFERENCES inventory_location (location_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_store_capacity CHECK (stock_capacity > 0)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '门店（库存地点ISA子表）';

-- 3. 云仓（ISA 子表：共享库存地点主键，专司线上履约与即时配送）
CREATE TABLE cloud_warehouse (
    location_id        VARCHAR(16) NOT NULL COMMENT '地点编号（PK+FK，引用库存地点）',
    fulfillment_window VARCHAR(40) NOT NULL COMMENT '履约时段（如 07:00-23:00）',
    storage_capacity   INT         NOT NULL COMMENT '库容上限（件）',
    CONSTRAINT pk_cloud_warehouse PRIMARY KEY (location_id),
    CONSTRAINT fk_warehouse_location FOREIGN KEY (location_id)
        REFERENCES inventory_location (location_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_warehouse_capacity CHECK (storage_capacity > 0)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '云仓（库存地点ISA子表）';

-- 4. 员工（覆盖第1章1.3节全部内部业务岗位）
CREATE TABLE employee (
    employee_id   VARCHAR(16) NOT NULL COMMENT '员工工号（PK，如 EMP001）',
    employee_name VARCHAR(40) NOT NULL COMMENT '员工姓名',
    position      VARCHAR(30) NOT NULL COMMENT '岗位名称（9类业务岗位）',
    location_id   VARCHAR(16) NOT NULL COMMENT '所属库存地点编号（FK）',
    CONSTRAINT pk_employee PRIMARY KEY (employee_id),
    CONSTRAINT fk_employee_location FOREIGN KEY (location_id)
        REFERENCES inventory_location (location_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_employee_position CHECK (
        position IN (
            '会籍业务员', '门店收银员', '云仓拣货出库员', '库存管理员',
            '采购员', '收货验收员', '售后专员', '运营经理', '系统管理员'
        )
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '员工表';

-- 5. 会员（会籍账户主体，手机号与姓名不额外假定全局唯一）
CREATE TABLE member (
    member_id         VARCHAR(16) NOT NULL COMMENT '会员号（PK，如 M00001）',
    member_name       VARCHAR(40) NOT NULL COMMENT '主卡会员姓名',
    phone             VARCHAR(20) NOT NULL COMMENT '联系电话',
    register_channel  VARCHAR(20) NOT NULL DEFAULT '门店现场' COMMENT '注册渠道（门店现场/线上辅助登记）',
    membership_status VARCHAR(20) NOT NULL DEFAULT '有效' COMMENT '会籍状态（有效/已过期/冻结/注销）',
    CONSTRAINT pk_member PRIMARY KEY (member_id),
    CONSTRAINT chk_member_channel CHECK (
        register_channel IN ('门店现场', '线上辅助登记')
    ),
    CONSTRAINT chk_member_status CHECK (
        membership_status IN ('有效', '已过期', '冻结', '注销')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '会员账户表';

-- 6. 会员卡（主卡与亲友卡共享同一会籍周期，订单记录实际用卡）
CREATE TABLE member_card (
    card_no             VARCHAR(20) NOT NULL COMMENT '会员卡号（PK，如 SC800001）',
    member_id           VARCHAR(16) NOT NULL COMMENT '归属会员号（FK）',
    card_type           VARCHAR(20) NOT NULL COMMENT '卡类型（主卡/亲友卡）',
    holder_name         VARCHAR(40) NOT NULL COMMENT '持卡人姓名',
    relation_to_primary VARCHAR(20) NOT NULL COMMENT '与主卡关系（主卡填本人，亲友卡填配偶/父母/子女/亲友）',
    holder_phone        VARCHAR(20) NOT NULL COMMENT '持卡人手机号',
    card_status         VARCHAR(20) NOT NULL DEFAULT '正常' COMMENT '卡状态（正常/挂失/停用/注销）',
    activation_status   VARCHAR(20) NOT NULL DEFAULT '已激活' COMMENT '激活状态（待激活/已激活）',
    CONSTRAINT pk_member_card PRIMARY KEY (card_no),
    CONSTRAINT fk_card_member FOREIGN KEY (member_id)
        REFERENCES member (member_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_card_type CHECK (card_type IN ('主卡', '亲友卡')),
    CONSTRAINT chk_card_relation CHECK (
        (card_type = '主卡' AND relation_to_primary = '本人')
        OR (card_type = '亲友卡' AND relation_to_primary IN ('配偶', '父母', '子女', '亲友'))
    ),
    CONSTRAINT chk_card_status CHECK (
        card_status IN ('正常', '挂失', '停用', '注销')
    ),
    CONSTRAINT chk_card_activation CHECK (
        activation_status IN ('待激活', '已激活')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '会员卡表';

-- 7. 缴费记录（办卡或续费缴费，外键仅引用门店子表，杜绝云仓受理缴费）
CREATE TABLE membership_payment (
    payment_no   VARCHAR(24)   NOT NULL COMMENT '缴费单号（PK，如 MP20260101001）',
    card_no      VARCHAR(20)   NOT NULL COMMENT '办理所用会员卡号（FK）',
    store_id     VARCHAR(16)   NOT NULL COMMENT '受理门店编号（FK，仅引用门店子表）',
    handler_id   VARCHAR(16)   NOT NULL COMMENT '经办会籍业务员工号（FK）',
    payment_type VARCHAR(20)   NOT NULL COMMENT '缴费类型（新办普通会籍/续费普通会籍/新办卓越会籍/续费卓越会籍）',
    amount       DECIMAL(10,2) NOT NULL COMMENT '缴费金额（元，如普通260/卓越680）',
    paid_at      DATETIME      NOT NULL COMMENT '缴费时间',
    CONSTRAINT pk_membership_payment PRIMARY KEY (payment_no),
    CONSTRAINT fk_mpay_card FOREIGN KEY (card_no)
        REFERENCES member_card (card_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_mpay_store FOREIGN KEY (store_id)
        REFERENCES store (location_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_mpay_handler FOREIGN KEY (handler_id)
        REFERENCES employee (employee_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_mpay_type CHECK (
        payment_type IN ('新办普通会籍', '续费普通会籍', '新办卓越会籍', '续费卓越会籍')
    ),
    CONSTRAINT chk_mpay_amount CHECK (amount > 0)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '会籍缴费记录表';

-- 8. 会籍周期（弱实体：PK=(会员号,周期起)，AK=缴费单号 实现与缴费记录 1:1）
CREATE TABLE membership_period (
    member_id       VARCHAR(16) NOT NULL COMMENT '会员号（PK1，FK）',
    period_start    DATE        NOT NULL COMMENT '周期起始日期（PK2）',
    period_end      DATE        NOT NULL COMMENT '周期截止日期',
    membership_type VARCHAR(20) NOT NULL COMMENT '会籍类型（普通会籍/卓越会籍）',
    payment_no      VARCHAR(24) NOT NULL COMMENT '关联缴费单号（AK 非空唯一，FK 1:1）',
    CONSTRAINT pk_membership_period PRIMARY KEY (member_id, period_start),
    CONSTRAINT uq_mperiod_payment UNIQUE (payment_no),
    CONSTRAINT fk_mperiod_member FOREIGN KEY (member_id)
        REFERENCES member (member_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_mperiod_payment FOREIGN KEY (payment_no)
        REFERENCES membership_payment (payment_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_mperiod_type CHECK (
        membership_type IN ('普通会籍', '卓越会籍')
    ),
    CONSTRAINT chk_mperiod_dates CHECK (period_end > period_start)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '会籍周期表（弱实体）';


-- ============================================================================
-- 主题二：商品与供货（7 张表）
-- 拓扑顺序：9.product_sku / 10.manufacturer -> 11.product_batch
--           -> 12.supplier -> 13.supplier_category / 14.supplier_qualification / 15.supply_agreement
-- ============================================================================

-- 9. 商品 SKU（标准存储条件与双价格体系、线上及会员购买限制、补货阈值）
CREATE TABLE product_sku (
    sku_id            VARCHAR(16)   NOT NULL COMMENT '商品SKU编码（PK，如 SKU00001）',
    product_name      VARCHAR(100)  NOT NULL COMMENT '商品品名',
    category          VARCHAR(40)   NOT NULL COMMENT '商品品类（乳品烘焙/生鲜肉禽/冷冻食品/粮油干货/酒水饮料/家居百货）',
    specification     VARCHAR(60)   NOT NULL COMMENT '包装规格（如 950ml*2瓶）',
    storage_condition VARCHAR(20)   NOT NULL COMMENT '标准存储条件（常温/冷藏/冷冻）',
    shelf_life_days   INT           NOT NULL COMMENT '保质期天数',
    member_price      DECIMAL(10,2) NOT NULL COMMENT '当前会员价（元）',
    non_member_price  DECIMAL(10,2) NOT NULL COMMENT '当前线上非会员价（元）',
    online_saleable   TINYINT(1)    NOT NULL DEFAULT 1 COMMENT '是否可线上销售（1是/0否）',
    member_only       TINYINT(1)    NOT NULL DEFAULT 0 COMMENT '是否仅会员可购（1是/0否）',
    reorder_threshold INT           NOT NULL DEFAULT 10 COMMENT '单地点补货阈值（件）',
    CONSTRAINT pk_product_sku PRIMARY KEY (sku_id),
    CONSTRAINT chk_sku_storage CHECK (
        storage_condition IN ('常温', '冷藏', '冷冻')
    ),
    CONSTRAINT chk_sku_shelf_life CHECK (shelf_life_days > 0),
    CONSTRAINT chk_sku_prices CHECK (
        member_price > 0 AND non_member_price >= member_price
    ),
    CONSTRAINT chk_sku_flags CHECK (
        online_saleable IN (0, 1) AND member_only IN (0, 1)
    ),
    CONSTRAINT chk_sku_threshold CHECK (reorder_threshold >= 0)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '商品SKU主档表';

-- 10. 生产厂商（独立于签约供应商，支撑批次质量源头追溯；生产许可证号不假定全局唯一）
CREATE TABLE manufacturer (
    manufacturer_id       VARCHAR(16)  NOT NULL COMMENT '生产厂商编号（PK，如 MFR001）',
    manufacturer_name     VARCHAR(100) NOT NULL COMMENT '生产厂商名称',
    production_license_no VARCHAR(40)  NOT NULL COMMENT '食品/工业产品生产许可证号（如 SC...）',
    origin                VARCHAR(60)  NOT NULL COMMENT '产地',
    CONSTRAINT pk_manufacturer PRIMARY KEY (manufacturer_id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '生产厂商表';

-- 11. 商品批次（不冗余存储条件，通过 SKU 关联查询标准存储条件）
CREATE TABLE product_batch (
    batch_no        VARCHAR(28) NOT NULL COMMENT '商品批次号（PK，如 B20261201SKU01A）',
    sku_id          VARCHAR(16) NOT NULL COMMENT '商品SKU编码（FK）',
    manufacturer_id VARCHAR(16) NOT NULL COMMENT '生产厂商编号（FK）',
    production_date DATE        NOT NULL COMMENT '生产日期',
    expiry_date     DATE        NOT NULL COMMENT '到期日',
    CONSTRAINT pk_product_batch PRIMARY KEY (batch_no),
    CONSTRAINT fk_batch_sku FOREIGN KEY (sku_id)
        REFERENCES product_sku (sku_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_batch_manufacturer FOREIGN KEY (manufacturer_id)
        REFERENCES manufacturer (manufacturer_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_batch_dates CHECK (expiry_date >= production_date)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '商品批次档案表';

-- 12. 供应商（AK=统一社会信用代码）
CREATE TABLE supplier (
    supplier_id       VARCHAR(16)  NOT NULL COMMENT '供应商编号（PK，如 SUP001）',
    supplier_name     VARCHAR(100) NOT NULL COMMENT '供应商名称',
    credit_code       CHAR(18)     NOT NULL COMMENT '统一社会信用代码（AK 18位非空唯一）',
    admission_status  VARCHAR(20)  NOT NULL DEFAULT '已准入' COMMENT '准入状态（待审核/已准入/暂停合作/已清退）',
    settlement_method VARCHAR(30)  NOT NULL COMMENT '结算方式（月结30天/月结60天/货到付款/预付定金）',
    CONSTRAINT pk_supplier PRIMARY KEY (supplier_id),
    CONSTRAINT uq_supplier_credit_code UNIQUE (credit_code),
    CONSTRAINT chk_supplier_credit_len CHECK (CHAR_LENGTH(credit_code) = 18),
    CONSTRAINT chk_supplier_status CHECK (
        admission_status IN ('待审核', '已准入', '暂停合作', '已清退')
    ),
    CONSTRAINT chk_supplier_settlement CHECK (
        settlement_method IN ('月结30天', '月结60天', '货到付款', '预付定金')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '供应商主档表';

-- 13. 供应商供货品类（1NF 多值属性拆分表）
CREATE TABLE supplier_category (
    supplier_id VARCHAR(16) NOT NULL COMMENT '供应商编号（PK1，FK）',
    category    VARCHAR(40) NOT NULL COMMENT '供货品类（PK2）',
    CONSTRAINT pk_supplier_category PRIMARY KEY (supplier_id, category),
    CONSTRAINT fk_supcat_supplier FOREIGN KEY (supplier_id)
        REFERENCES supplier (supplier_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '供应商供货品类表（1NF拆分）';

-- 14. 资质（供应商持证记录及有效期审核）
CREATE TABLE supplier_qualification (
    qualification_id VARCHAR(20) NOT NULL COMMENT '资质编号（PK，如 QUAL001）',
    supplier_id      VARCHAR(16) NOT NULL COMMENT '供应商编号（FK）',
    certificate_type VARCHAR(50) NOT NULL COMMENT '证件类型（营业执照/食品经营许可证/冷链运输资质/进口报关检疫证）',
    valid_until      DATE        NOT NULL COMMENT '有效期至',
    review_result    VARCHAR(20) NOT NULL COMMENT '审核结果（待审核/审核通过/已驳回）',
    CONSTRAINT pk_supplier_qualification PRIMARY KEY (qualification_id),
    CONSTRAINT fk_qual_supplier FOREIGN KEY (supplier_id)
        REFERENCES supplier (supplier_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_qual_review CHECK (
        review_result IN ('待审核', '审核通过', '已驳回')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '供应商资质表';

-- 15. 供货协议（M:N 联系表，含生效日支持续签历史，区间不重叠由触发器保证）
CREATE TABLE supply_agreement (
    supplier_id      VARCHAR(16) NOT NULL COMMENT '供应商编号（PK1，FK）',
    sku_id           VARCHAR(16) NOT NULL COMMENT '商品SKU编码（PK2，FK）',
    effective_date   DATE        NOT NULL COMMENT '协议生效日（PK3）',
    termination_date DATE        NULL     COMMENT '协议终止日（可空，空表示长期有效）',
    CONSTRAINT pk_supply_agreement PRIMARY KEY (supplier_id, sku_id, effective_date),
    CONSTRAINT fk_agree_supplier FOREIGN KEY (supplier_id)
        REFERENCES supplier (supplier_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_agree_sku FOREIGN KEY (sku_id)
        REFERENCES product_sku (sku_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_agree_dates CHECK (
        termination_date IS NULL OR termination_date >= effective_date
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '供货协议表（供应商-SKU多对多联系）';


-- ============================================================================
-- 主题三：采购与验收（5 张表）
-- 拓扑顺序：16.purchase_order -> 17.purchase_order_item -> 18.goods_receipt
--           -> 19.goods_receipt_item -> 20.replenishment_alert
-- ============================================================================

-- 16. 采购单
CREATE TABLE purchase_order (
    po_no              VARCHAR(24) NOT NULL COMMENT '采购单号（PK，如 PO2026120101）',
    supplier_id        VARCHAR(16) NOT NULL COMMENT '供应商编号（FK）',
    target_location_id VARCHAR(16) NOT NULL COMMENT '目标收货库存地点编号（FK）',
    purchaser_id       VARCHAR(16) NOT NULL COMMENT '采购员工号（FK）',
    ordered_at         DATETIME    NOT NULL COMMENT '采购下单时间',
    po_status          VARCHAR(20) NOT NULL DEFAULT '已下单' COMMENT '单据状态（已下单/部分收货/已完成/已取消）',
    CONSTRAINT pk_purchase_order PRIMARY KEY (po_no),
    CONSTRAINT fk_po_supplier FOREIGN KEY (supplier_id)
        REFERENCES supplier (supplier_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_po_target_location FOREIGN KEY (target_location_id)
        REFERENCES inventory_location (location_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_po_purchaser FOREIGN KEY (purchaser_id)
        REFERENCES employee (employee_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_po_status CHECK (
        po_status IN ('已下单', '部分收货', '已完成', '已取消')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '采购单头表';

-- 17. 采购明细（弱实体：PK=(采购单号,行号)，AK=采购行标识；不存派生列“已收数量”）
CREATE TABLE purchase_order_item (
    po_no      VARCHAR(24) NOT NULL COMMENT '采购单号（PK1，FK）',
    line_no    INT         NOT NULL COMMENT '采购行号（PK2，单内从1递增）',
    po_item_id BIGINT      NOT NULL AUTO_INCREMENT COMMENT '采购行标识（AK 单列非空唯一，供实收明细简洁引用）',
    sku_id     VARCHAR(16) NOT NULL COMMENT '商品SKU编码（FK）',
    order_qty  INT         NOT NULL COMMENT '采购数量（件）',
    CONSTRAINT pk_purchase_order_item PRIMARY KEY (po_no, line_no),
    CONSTRAINT uq_po_item_id UNIQUE (po_item_id),
    CONSTRAINT fk_poi_po FOREIGN KEY (po_no)
        REFERENCES purchase_order (po_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_poi_sku FOREIGN KEY (sku_id)
        REFERENCES product_sku (sku_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_poi_line_no CHECK (line_no > 0),
    CONSTRAINT chk_poi_order_qty CHECK (order_qty > 0)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '采购明细表（弱实体）';

-- 18. 验收单（同一采购单可分批到货产生多张验收单；按实记录到货地点留存证据）
CREATE TABLE goods_receipt (
    receipt_no           VARCHAR(24) NOT NULL COMMENT '验收单号（PK，如 GR2026120201）',
    po_no                VARCHAR(24) NOT NULL COMMENT '关联采购单号（FK）',
    received_location_id VARCHAR(16) NOT NULL COMMENT '实际到货地点编号（FK）',
    inspector_id         VARCHAR(16) NOT NULL COMMENT '收货验收员工号（FK）',
    inspected_at         DATETIME    NOT NULL COMMENT '验收时间',
    inspection_result    VARCHAR(20) NOT NULL COMMENT '整单验收结果（全部合格/部分合格/全部拒收）',
    CONSTRAINT pk_goods_receipt PRIMARY KEY (receipt_no),
    CONSTRAINT fk_gr_po FOREIGN KEY (po_no)
        REFERENCES purchase_order (po_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_gr_location FOREIGN KEY (received_location_id)
        REFERENCES inventory_location (location_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_gr_inspector FOREIGN KEY (inspector_id)
        REFERENCES employee (employee_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_gr_result CHECK (
        inspection_result IN ('全部合格', '部分合格', '全部拒收')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '到货验收单头表';

-- 19. 实收明细（弱实体：PK=(验收单号,行号)，通过AK po_item_id引用采购明细保护2NF）
CREATE TABLE goods_receipt_item (
    receipt_no                 VARCHAR(24) NOT NULL COMMENT '验收单号（PK1，FK）',
    line_no                    INT         NOT NULL COMMENT '实收行号（PK2）',
    po_item_id                 BIGINT      NOT NULL COMMENT '核销的采购行标识（FK -> purchase_order_item.po_item_id）',
    supplier_lot_no            VARCHAR(40) NOT NULL COMMENT '随货单来货批号（现场快照）',
    received_qty               INT         NOT NULL COMMENT '本次到货实收/清点数量（件）',
    measured_storage_condition VARCHAR(20) NOT NULL COMMENT '现场实测存储条件（常温/冷藏/冷冻/温控异常）',
    line_result                VARCHAR(20) NOT NULL COMMENT '行验收结果（合格/拒收）',
    created_batch_no           VARCHAR(28) NULL     COMMENT '合格建档批次号（可空FK：合格必填，拒收必须为空）',
    CONSTRAINT pk_goods_receipt_item PRIMARY KEY (receipt_no, line_no),
    CONSTRAINT fk_gri_receipt FOREIGN KEY (receipt_no)
        REFERENCES goods_receipt (receipt_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_gri_po_item FOREIGN KEY (po_item_id)
        REFERENCES purchase_order_item (po_item_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_gri_batch FOREIGN KEY (created_batch_no)
        REFERENCES product_batch (batch_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_gri_line_no CHECK (line_no > 0),
    CONSTRAINT chk_gri_qty CHECK (received_qty > 0),
    CONSTRAINT chk_gri_measured_cond CHECK (
        measured_storage_condition IN ('常温', '冷藏', '冷冻', '温控异常')
    ),
    CONSTRAINT chk_gri_result_batch CHECK (
        (line_result = '合格' AND created_batch_no IS NOT NULL)
        OR (line_result = '拒收' AND created_batch_no IS NULL)
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '实收明细表（弱实体）';

-- 20. 补货提醒（保存触发瞬间的可售量快照与阈值快照，关联可空采购单号）
CREATE TABLE replenishment_alert (
    alert_id           BIGINT      NOT NULL AUTO_INCREMENT COMMENT '补货提醒号（PK）',
    location_id        VARCHAR(16) NOT NULL COMMENT '触发库存地点编号（FK）',
    sku_id             VARCHAR(16) NOT NULL COMMENT '触发商品SKU编码（FK）',
    available_snapshot INT         NOT NULL COMMENT '触发时可售量快照',
    threshold_snapshot INT         NOT NULL COMMENT '触发时补货阈值快照',
    generated_at       DATETIME    NOT NULL COMMENT '提醒生成时间',
    alert_status       VARCHAR(20) NOT NULL DEFAULT '待处理' COMMENT '提醒状态（待处理/已转采购/已解除/已忽略）',
    po_no              VARCHAR(24) NULL     COMMENT '关联采购单号（可空FK，确认采购后回填）',
    CONSTRAINT pk_replenishment_alert PRIMARY KEY (alert_id),
    CONSTRAINT fk_alert_location FOREIGN KEY (location_id)
        REFERENCES inventory_location (location_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_alert_sku FOREIGN KEY (sku_id)
        REFERENCES product_sku (sku_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_alert_po FOREIGN KEY (po_no)
        REFERENCES purchase_order (po_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_alert_snapshots CHECK (
        threshold_snapshot >= 0 AND available_snapshot < threshold_snapshot
    ),
    CONSTRAINT chk_alert_status CHECK (
        alert_status IN ('待处理', '已转采购', '已解除', '已忽略')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '补货提醒表';


-- ============================================================================
-- 主题四（前置库存主表）：批次库存（第34表前置创建，供库存预占与实际销售批次外键引用）
-- 说明：批次库存仅依赖 inventory_location 与 product_batch，拓扑上位于销售履约之前。
-- ============================================================================

-- 34. 批次库存（弱实体：PK=(地点编号,批次号)，AK=库存项号；仅存实物在库量，不存预占量与可售余额）
CREATE TABLE batch_inventory (
    location_id   VARCHAR(16) NOT NULL COMMENT '库存地点编号（PK1，FK）',
    batch_no      VARCHAR(28) NOT NULL COMMENT '商品批次号（PK2，FK）',
    stock_item_id BIGINT      NOT NULL AUTO_INCREMENT COMMENT '库存项号（AK 单列非空唯一，供预占/销售分摊/流水引用）',
    on_hand_qty   INT         NOT NULL DEFAULT 0 COMMENT '实物在库量（件，>=0，C01）',
    batch_status  VARCHAR(20) NOT NULL DEFAULT '正常可售' COMMENT '批次状态（正常可售/临期预警/质量冻结/已过期）',
    CONSTRAINT pk_batch_inventory PRIMARY KEY (location_id, batch_no),
    CONSTRAINT uq_bi_stock_item_id UNIQUE (stock_item_id),
    CONSTRAINT fk_bi_location FOREIGN KEY (location_id)
        REFERENCES inventory_location (location_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_bi_batch FOREIGN KEY (batch_no)
        REFERENCES product_batch (batch_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_bi_on_hand CHECK (on_hand_qty >= 0),
    CONSTRAINT chk_bi_status CHECK (
        batch_status IN ('正常可售', '临期预警', '质量冻结', '已过期')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '批次库存表（地点×批次弱实体）';


-- ============================================================================
-- 主题四：销售与履约（9 张表）
-- 拓扑顺序：21.guest_buyer / 22.delivery_zone -> 23.warehouse_coverage
--           -> 24.sales_order -> 25.sales_order_item -> 26.payment_record / 27.delivery_order
--           -> 28.stock_reservation / 29.sales_batch_allocation
-- ============================================================================

-- 21. 非会员购买人（线上非会员下单属于课程原型设定）
CREATE TABLE guest_buyer (
    buyer_id   VARCHAR(16) NOT NULL COMMENT '非会员购买人编号（PK，如 G00001）',
    buyer_name VARCHAR(40) NOT NULL COMMENT '购买人姓名',
    phone      VARCHAR(20) NOT NULL COMMENT '联系电话',
    CONSTRAINT pk_guest_buyer PRIMARY KEY (buyer_id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '线上非会员购买人表';

-- 22. 配送区域
CREATE TABLE delivery_zone (
    zone_id          VARCHAR(16)  NOT NULL COMMENT '配送区域编号（PK，如 Z001）',
    city             VARCHAR(40)  NOT NULL COMMENT '所属城市（原型限定同一城市：杭州市）',
    zone_description VARCHAR(200) NOT NULL COMMENT '配送范围描述（街道/商圈边界）',
    CONSTRAINT pk_delivery_zone PRIMARY KEY (zone_id)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '配送区域表';

-- 23. 云仓覆盖（M:N 联系表：外键仅引用云仓子表，杜绝门店混入配送覆盖）
CREATE TABLE warehouse_coverage (
    warehouse_id VARCHAR(16) NOT NULL COMMENT '云仓编号（PK1，FK 仅引用云仓子表）',
    zone_id      VARCHAR(16) NOT NULL COMMENT '配送区域编号（PK2，FK）',
    CONSTRAINT pk_warehouse_coverage PRIMARY KEY (warehouse_id, zone_id),
    CONSTRAINT fk_cov_warehouse FOREIGN KEY (warehouse_id)
        REFERENCES cloud_warehouse (location_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_cov_zone FOREIGN KEY (zone_id)
        REFERENCES delivery_zone (zone_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '云仓配送覆盖表（云仓-区域多对多联系）';

-- 24. 销售订单（不落冗余列：订单渠道、顾客类型、价格类型、实收金额均由视图实时推导）
CREATE TABLE sales_order (
    order_no            VARCHAR(24)   NOT NULL COMMENT '销售订单号（PK，如 SO202612050001）',
    card_no             VARCHAR(20)   NULL     COMMENT '实际使用会员卡号（可空FK，与buyer_id满足C08 XOR互斥）',
    buyer_id            VARCHAR(16)   NULL     COMMENT '非会员购买人编号（可空FK，与card_no满足C08 XOR互斥）',
    fulfill_location_id VARCHAR(16)   NOT NULL COMMENT '锁定履约地点编号（FK：门店=线下订单，云仓=线上订单）',
    zone_id             VARCHAR(16)   NULL     COMMENT '配送区域编号（可空FK：线上必填，门店必须为空）',
    cashier_id          VARCHAR(16)   NULL     COMMENT '门店收银员工号（可空FK：门店必填，线上必须为空）',
    ordered_at          DATETIME      NOT NULL COMMENT '下单/结账时间',
    shipping_fee        DECIMAL(10,2) NOT NULL DEFAULT 0.00 COMMENT '运费（元，门店订单为0）',
    address_snapshot    VARCHAR(255)  NULL     COMMENT '收货地址快照（线上必填，门店必须为空）',
    order_status        VARCHAR(20)   NOT NULL COMMENT '订单状态（待支付/已支付/已出库/已完成/已取消/退货中/已退货）',
    CONSTRAINT pk_sales_order PRIMARY KEY (order_no),
    CONSTRAINT fk_so_card FOREIGN KEY (card_no)
        REFERENCES member_card (card_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_so_buyer FOREIGN KEY (buyer_id)
        REFERENCES guest_buyer (buyer_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_so_location FOREIGN KEY (fulfill_location_id)
        REFERENCES inventory_location (location_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_so_zone FOREIGN KEY (zone_id)
        REFERENCES delivery_zone (zone_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_so_cashier FOREIGN KEY (cashier_id)
        REFERENCES employee (employee_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    -- C08：会员卡号与非会员购买人编号严格异或（XOR）
    CONSTRAINT chk_so_customer_xor CHECK (
        (card_no IS NOT NULL AND buyer_id IS NULL)
        OR (card_no IS NULL AND buyer_id IS NOT NULL)
    ),
    -- 渠道字段组合一致性：门店单（无区域/无地址/有收银员/0运费） vs 线上单（有区域/有地址/无收银员）
    CONSTRAINT chk_so_channel_fields CHECK (
        (zone_id IS NULL AND address_snapshot IS NULL AND cashier_id IS NOT NULL AND shipping_fee = 0)
        OR (zone_id IS NOT NULL AND address_snapshot IS NOT NULL AND cashier_id IS NULL)
    ),
    -- 非会员仅允许线上下单（门店必须持有效会员卡结账）
    CONSTRAINT chk_so_guest_online_only CHECK (
        buyer_id IS NULL OR zone_id IS NOT NULL
    ),
    CONSTRAINT chk_so_shipping_fee CHECK (shipping_fee >= 0),
    CONSTRAINT chk_so_status CHECK (
        order_status IN ('待支付', '已支付', '已出库', '已完成', '已取消', '退货中', '已退货')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '销售订单头表';

-- 25. 订单明细（弱实体：PK=(订单号,行号)；保留成交单价历史快照，不存已退数量/已退金额）
CREATE TABLE sales_order_item (
    order_no   VARCHAR(24)   NOT NULL COMMENT '销售订单号（PK1，FK）',
    line_no    INT           NOT NULL COMMENT '订单明细行号（PK2，单内从1递增）',
    sku_id     VARCHAR(16)   NOT NULL COMMENT '商品SKU编码（FK）',
    quantity   INT           NOT NULL COMMENT '购买数量（件）',
    deal_price DECIMAL(10,2) NOT NULL COMMENT '成交单价快照（元，后续调价不影响历史订单）',
    CONSTRAINT pk_sales_order_item PRIMARY KEY (order_no, line_no),
    CONSTRAINT fk_soi_order FOREIGN KEY (order_no)
        REFERENCES sales_order (order_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_soi_sku FOREIGN KEY (sku_id)
        REFERENCES product_sku (sku_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_soi_line_no CHECK (line_no > 0),
    CONSTRAINT chk_soi_qty CHECK (quantity > 0),
    CONSTRAINT chk_soi_deal_price CHECK (deal_price >= 0)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '销售订单明细表（弱实体）';

-- 26. 支付记录
CREATE TABLE payment_record (
    payment_txn_no VARCHAR(28)   NOT NULL COMMENT '支付流水号（PK，如 PAY202612050001）',
    order_no       VARCHAR(24)   NOT NULL COMMENT '关联销售订单号（FK）',
    payment_method VARCHAR(20)   NOT NULL COMMENT '支付方式（微信支付/支付宝/银联云闪付/银行卡/现金）',
    amount         DECIMAL(10,2) NOT NULL COMMENT '支付金额（元）',
    paid_at        DATETIME      NOT NULL COMMENT '支付时间',
    payment_status VARCHAR(20)   NOT NULL COMMENT '支付状态（待支付/支付成功/支付失败/已撤销）',
    CONSTRAINT pk_payment_record PRIMARY KEY (payment_txn_no),
    CONSTRAINT fk_pay_order FOREIGN KEY (order_no)
        REFERENCES sales_order (order_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_pay_method CHECK (
        payment_method IN ('微信支付', '支付宝', '银联云闪付', '银行卡', '现金')
    ),
    CONSTRAINT chk_pay_amount CHECK (amount > 0),
    CONSTRAINT chk_pay_status CHECK (
        payment_status IN ('待支付', '支付成功', '支付失败', '已撤销')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '订单支付记录表';

-- 27. 配送单（AK=订单号，与销售订单 1:0..1 可选一对一，仅线上订单出库时生成）
CREATE TABLE delivery_order (
    delivery_no     VARCHAR(24) NOT NULL COMMENT '配送单号（PK，如 DL202612050001）',
    order_no        VARCHAR(24) NOT NULL COMMENT '关联线上销售订单号（AK 非空唯一，FK 1:0..1）',
    carrier         VARCHAR(40) NOT NULL COMMENT '配送服务商（如 达达快送/顺丰同城/山姆极速达专送）',
    courier_name    VARCHAR(40) NOT NULL COMMENT '配送员姓名及工号标识',
    delivery_status VARCHAR(20) NOT NULL DEFAULT '待取货' COMMENT '配送状态（待取货/配送中/已送达/配送异常）',
    delivered_at    DATETIME    NULL     COMMENT '实际送达时间（未送达时为空）',
    CONSTRAINT pk_delivery_order PRIMARY KEY (delivery_no),
    CONSTRAINT uq_delivery_order_no UNIQUE (order_no),
    CONSTRAINT fk_delivery_order FOREIGN KEY (order_no)
        REFERENCES sales_order (order_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_delivery_status CHECK (
        delivery_status IN ('待取货', '配送中', '已送达', '配送异常')
    ),
    CONSTRAINT chk_delivery_time CHECK (
        (delivery_status = '已送达' AND delivered_at IS NOT NULL)
        OR (delivery_status <> '已送达' AND delivered_at IS NULL)
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '线上订单配送单表';

-- 28. 库存预占（弱实体：PK=(订单号,行号,库存项号)；下单预占、取消释放、出库转已扣减）
CREATE TABLE stock_reservation (
    order_no           VARCHAR(24) NOT NULL COMMENT '销售订单号（PK1，复合FK1）',
    line_no            INT         NOT NULL COMMENT '订单明细行号（PK2，复合FK2）',
    stock_item_id      BIGINT      NOT NULL COMMENT '预占库存项号（PK3，FK -> batch_inventory.stock_item_id）',
    reserved_qty       INT         NOT NULL COMMENT '预占数量（件）',
    reservation_status VARCHAR(20) NOT NULL DEFAULT '有效' COMMENT '预占状态（有效/已释放/已扣减）',
    reserved_at        DATETIME    NOT NULL COMMENT '预占时间',
    CONSTRAINT pk_stock_reservation PRIMARY KEY (order_no, line_no, stock_item_id),
    CONSTRAINT fk_res_order_item FOREIGN KEY (order_no, line_no)
        REFERENCES sales_order_item (order_no, line_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_res_stock_item FOREIGN KEY (stock_item_id)
        REFERENCES batch_inventory (stock_item_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_res_qty CHECK (reserved_qty > 0),
    CONSTRAINT chk_res_status CHECK (
        reservation_status IN ('有效', '已释放', '已扣减')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '线上订单库存预占表（弱实体）';

-- 29. 实际销售批次（弱实体：PK=(订单号,行号,库存项号)，AK=销售分摊号；支持多批次凑单与精确退货追溯）
CREATE TABLE sales_batch_allocation (
    order_no      VARCHAR(24) NOT NULL COMMENT '销售订单号（PK1，复合FK1）',
    line_no       INT         NOT NULL COMMENT '订单明细行号（PK2，复合FK2）',
    stock_item_id BIGINT      NOT NULL COMMENT '实际出货库存项号（PK3，FK -> batch_inventory.stock_item_id）',
    allocation_id BIGINT      NOT NULL AUTO_INCREMENT COMMENT '销售分摊号（AK 单列非空唯一，供退货明细引用）',
    sold_qty      INT         NOT NULL COMMENT '该批次实际售出数量（件）',
    CONSTRAINT pk_sales_batch_allocation PRIMARY KEY (order_no, line_no, stock_item_id),
    CONSTRAINT uq_sba_allocation_id UNIQUE (allocation_id),
    CONSTRAINT fk_sba_order_item FOREIGN KEY (order_no, line_no)
        REFERENCES sales_order_item (order_no, line_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_sba_stock_item FOREIGN KEY (stock_item_id)
        REFERENCES batch_inventory (stock_item_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_sba_sold_qty CHECK (sold_qty > 0)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '实际销售批次分摊表（弱实体）';


-- ============================================================================
-- 主题五：退货与退款（4 张表）
-- 拓扑顺序：30.return_order -> 31.return_item -> 32.refund_record -> 33.refund_allocation
-- ============================================================================

-- 30. 退货单（不落冗余列“渠道”与“退款金额”，按原销售订单及退款记录实时推导）
CREATE TABLE return_order (
    return_no           VARCHAR(24)  NOT NULL COMMENT '退货单号（PK，如 RO202612060001）',
    order_no            VARCHAR(24)  NOT NULL COMMENT '原销售订单号（FK）',
    receive_location_id VARCHAR(16)  NULL     COMMENT '退回接收地点编号（可空FK：签收/现场查验时记录门店或云仓）',
    inspector_id        VARCHAR(16)  NULL     COMMENT '审核或现场查验员工工号（可空FK）',
    applied_at          DATETIME     NOT NULL COMMENT '退货申请时间',
    reason              VARCHAR(200) NOT NULL COMMENT '退货原因说明',
    review_result       VARCHAR(20)  NULL     COMMENT '审核或查验结果（通过/驳回，待处理时为空）',
    reject_reason       VARCHAR(200) NULL     COMMENT '驳回原因（驳回时必填）',
    signed_at           DATETIME     NULL     COMMENT '退回商品签收/到店交接时间',
    return_status       VARCHAR(20)  NOT NULL COMMENT '退货状态（待审核/待查验/已驳回/待寄回/已签收待质检/待退款/已结算）',
    CONSTRAINT pk_return_order PRIMARY KEY (return_no),
    CONSTRAINT fk_ro_order FOREIGN KEY (order_no)
        REFERENCES sales_order (order_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_ro_location FOREIGN KEY (receive_location_id)
        REFERENCES inventory_location (location_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_ro_inspector FOREIGN KEY (inspector_id)
        REFERENCES employee (employee_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_ro_review_result CHECK (
        review_result IS NULL OR review_result IN ('通过', '驳回')
    ),
    CONSTRAINT chk_ro_reject_reason CHECK (
        (review_result = '驳回' AND reject_reason IS NOT NULL)
        OR (review_result IS NULL OR review_result = '通过')
    ),
    CONSTRAINT chk_ro_status CHECK (
        return_status IN ('待审核', '待查验', '已驳回', '待寄回', '已签收待质检', '待退款', '已结算')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '退货单头表';

-- 31. 退货明细（弱实体：PK=(退货单号,退货行号)，AK=退货行标识；引用实际销售批次保护2NF）
CREATE TABLE return_item (
    return_no       VARCHAR(24) NOT NULL COMMENT '退货单号（PK1，FK）',
    return_line_no  INT         NOT NULL COMMENT '退货行号（PK2，单内从1递增）',
    return_item_id  BIGINT      NOT NULL AUTO_INCREMENT COMMENT '退货行标识（AK 单列非空唯一，供退款分摊与退货记账来源引用）',
    allocation_id   BIGINT      NOT NULL COMMENT '原实际销售分摊号（FK -> sales_batch_allocation.allocation_id）',
    requested_qty   INT         NOT NULL COMMENT '申请退货数量（件）',
    approved_qty    INT         NULL     COMMENT '质检/查验核准退货数量（0 <= approved_qty <= requested_qty）',
    qc_result       VARCHAR(20) NULL     COMMENT '质检结果（完好可售/包装破损/质量问题/临期变质）',
    disposal_method VARCHAR(20) NULL     COMMENT '处置方式（重新入库/门店上架/报损销毁）',
    disposed_at     DATETIME    NULL     COMMENT '实物处置完成时间',
    CONSTRAINT pk_return_item PRIMARY KEY (return_no, return_line_no),
    CONSTRAINT uq_ri_return_item_id UNIQUE (return_item_id),
    CONSTRAINT fk_ri_return_order FOREIGN KEY (return_no)
        REFERENCES return_order (return_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_ri_allocation FOREIGN KEY (allocation_id)
        REFERENCES sales_batch_allocation (allocation_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_ri_line_no CHECK (return_line_no > 0),
    CONSTRAINT chk_ri_qty CHECK (
        requested_qty > 0
        AND (approved_qty IS NULL OR (approved_qty >= 0 AND approved_qty <= requested_qty))
    ),
    CONSTRAINT chk_ri_qc_result CHECK (
        qc_result IS NULL OR qc_result IN ('完好可售', '包装破损', '质量问题', '临期变质')
    ),
    CONSTRAINT chk_ri_disposal CHECK (
        disposal_method IS NULL OR disposal_method IN ('重新入库', '门店上架', '报损销毁')
    ),
    -- R13：质检判定不可售的退回商品严禁重新入库/上架
    CONSTRAINT chk_ri_qc_disposal_match CHECK (
        disposal_method IS NULL
        OR (qc_result = '完好可售' AND disposal_method IN ('重新入库', '门店上架'))
        OR (qc_result IN ('包装破损', '质量问题', '临期变质') AND disposal_method = '报损销毁')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '退货明细表（弱实体）';

-- 32. 退款记录（原路退回至原支付流水，仅售后专员岗位有权执行）
CREATE TABLE refund_record (
    refund_no          VARCHAR(24)   NOT NULL COMMENT '退款单号（PK，如 RF202612060001）',
    return_no          VARCHAR(24)   NOT NULL COMMENT '关联退货单号（FK）',
    payment_txn_no     VARCHAR(28)   NOT NULL COMMENT '原支付流水号（FK，原路退回依据）',
    refund_operator_id VARCHAR(16)   NOT NULL COMMENT '退款经办售后专员工号（FK）',
    amount             DECIMAL(10,2) NOT NULL COMMENT '本次退款金额（元）',
    refunded_at        DATETIME      NOT NULL COMMENT '退款执行时间',
    refund_status      VARCHAR(20)   NOT NULL DEFAULT '退款成功' COMMENT '退款状态（处理中/退款成功/退款失败）',
    CONSTRAINT pk_refund_record PRIMARY KEY (refund_no),
    CONSTRAINT fk_rf_return_order FOREIGN KEY (return_no)
        REFERENCES return_order (return_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_rf_payment FOREIGN KEY (payment_txn_no)
        REFERENCES payment_record (payment_txn_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_rf_operator FOREIGN KEY (refund_operator_id)
        REFERENCES employee (employee_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_rf_amount CHECK (amount > 0),
    CONSTRAINT chk_rf_status CHECK (
        refund_status IN ('处理中', '退款成功', '退款失败')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '退款记录表';

-- 33. 退款分摊（精细化对账表：记录单笔退款分摊到各条退货明细的金额）
CREATE TABLE refund_allocation (
    refund_no        VARCHAR(24)   NOT NULL COMMENT '退款单号（PK1，FK）',
    return_item_id   BIGINT        NOT NULL COMMENT '退货行标识（PK2，FK -> return_item.return_item_id）',
    allocated_amount DECIMAL(10,2) NOT NULL COMMENT '分摊到该退货行的退款金额（元）',
    CONSTRAINT pk_refund_allocation PRIMARY KEY (refund_no, return_item_id),
    CONSTRAINT fk_ra_refund FOREIGN KEY (refund_no)
        REFERENCES refund_record (refund_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_ra_return_item FOREIGN KEY (return_item_id)
        REFERENCES return_item (return_item_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_ra_amount CHECK (allocated_amount > 0)
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '退款分摊明细表';


-- ============================================================================
-- 主题六：库存与溯源（其余 6 张表；第 34 表 batch_inventory 已前置创建）
-- 拓扑顺序：35.stock_adjustment -> 36.stock_ledger
--           -> 37.ledger_src_sale / 38.ledger_src_receipt / 39.ledger_src_return / 40.ledger_src_adjustment
-- ============================================================================

-- 35. 库存调整单（盘点盘盈盘亏与日常报损单据）
CREATE TABLE stock_adjustment (
    adjustment_no     VARCHAR(24)  NOT NULL COMMENT '库存调整单号（PK，如 ADJ2026120701）',
    location_id       VARCHAR(16)  NOT NULL COMMENT '调整库存地点编号（FK）',
    operator_id       VARCHAR(16)  NOT NULL COMMENT '执行库存管理员/员工工号（FK）',
    adjustment_type   VARCHAR(20)  NOT NULL COMMENT '调整类型（盘点盘盈/盘点盘亏/日常报损）',
    adjustment_reason VARCHAR(200) NOT NULL COMMENT '调整原因说明',
    adjusted_at       DATETIME     NOT NULL COMMENT '调整执行时间',
    CONSTRAINT pk_stock_adjustment PRIMARY KEY (adjustment_no),
    CONSTRAINT fk_adj_location FOREIGN KEY (location_id)
        REFERENCES inventory_location (location_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_adj_operator FOREIGN KEY (operator_id)
        REFERENCES employee (employee_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_adj_type CHECK (
        adjustment_type IN ('盘点盘盈', '盘点盘亏', '日常报损')
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '库存调整单（盘点与报损）';

-- 36. 库存流水（所有影响实物在库量的原子台账，不设稀疏可空外键，来源拆分至4张溯源子表）
CREATE TABLE stock_ledger (
    ledger_id     BIGINT      NOT NULL AUTO_INCREMENT COMMENT '库存流水号（PK）',
    stock_item_id BIGINT      NOT NULL COMMENT '变动库存项号（FK -> batch_inventory.stock_item_id）',
    change_type   VARCHAR(20) NOT NULL COMMENT '变动类型（收货入库/销售出库/退货入库/退货报损/盘盈/盘亏/报损）',
    change_qty    INT         NOT NULL COMMENT '变动数量（入库/盘盈为正，出库/盘亏/报损为负）',
    occurred_at   DATETIME    NOT NULL COMMENT '流水发生时间',
    CONSTRAINT pk_stock_ledger PRIMARY KEY (ledger_id),
    CONSTRAINT fk_ledger_stock_item FOREIGN KEY (stock_item_id)
        REFERENCES batch_inventory (stock_item_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_ledger_type_sign CHECK (
        (change_type IN ('收货入库', '退货入库', '盘盈') AND change_qty > 0)
        OR (change_type IN ('销售出库', '退货报损', '盘亏', '报损') AND change_qty < 0)
    )
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '库存变动流水台账表';

-- 37. 销售记账来源（流水溯源子表 1/4：关联销售订单）
CREATE TABLE ledger_src_sale (
    ledger_id BIGINT      NOT NULL COMMENT '库存流水号（PK+FK 1:1）',
    order_no  VARCHAR(24) NOT NULL COMMENT '来源销售订单号（FK）',
    CONSTRAINT pk_ledger_src_sale PRIMARY KEY (ledger_id),
    CONSTRAINT fk_lss_ledger FOREIGN KEY (ledger_id)
        REFERENCES stock_ledger (ledger_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_lss_order FOREIGN KEY (order_no)
        REFERENCES sales_order (order_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '库存流水溯源：销售记账来源表';

-- 38. 收货记账来源（流水溯源子表 2/4：关联实收明细复合主键）
CREATE TABLE ledger_src_receipt (
    ledger_id  BIGINT      NOT NULL COMMENT '库存流水号（PK+FK 1:1）',
    receipt_no VARCHAR(24) NOT NULL COMMENT '来源验收单号（复合FK1）',
    line_no    INT         NOT NULL COMMENT '来源实收行号（复合FK2）',
    CONSTRAINT pk_ledger_src_receipt PRIMARY KEY (ledger_id),
    CONSTRAINT fk_lsrec_ledger FOREIGN KEY (ledger_id)
        REFERENCES stock_ledger (ledger_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_lsrec_receipt_item FOREIGN KEY (receipt_no, line_no)
        REFERENCES goods_receipt_item (receipt_no, line_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '库存流水溯源：收货记账来源表';

-- 39. 退货记账来源（流水溯源子表 3/4：统一通过 AK return_item_id 引用退货明细，与退款分摊一致）
CREATE TABLE ledger_src_return (
    ledger_id      BIGINT NOT NULL COMMENT '库存流水号（PK+FK 1:1）',
    return_item_id BIGINT NOT NULL COMMENT '来源退货行标识（FK -> return_item.return_item_id）',
    CONSTRAINT pk_ledger_src_return PRIMARY KEY (ledger_id),
    CONSTRAINT fk_lsret_ledger FOREIGN KEY (ledger_id)
        REFERENCES stock_ledger (ledger_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_lsret_return_item FOREIGN KEY (return_item_id)
        REFERENCES return_item (return_item_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '库存流水溯源：退货记账来源表';

-- 40. 调整记账来源（流水溯源子表 4/4：关联库存调整单）
CREATE TABLE ledger_src_adjustment (
    ledger_id     BIGINT      NOT NULL COMMENT '库存流水号（PK+FK 1:1）',
    adjustment_no VARCHAR(24) NOT NULL COMMENT '来源库存调整单号（FK）',
    CONSTRAINT pk_ledger_src_adjustment PRIMARY KEY (ledger_id),
    CONSTRAINT fk_lsadj_ledger FOREIGN KEY (ledger_id)
        REFERENCES stock_ledger (ledger_id)
        ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_lsadj_adjustment FOREIGN KEY (adjustment_no)
        REFERENCES stock_adjustment (adjustment_no)
        ON DELETE RESTRICT ON UPDATE RESTRICT
) ENGINE = InnoDB DEFAULT CHARSET = utf8mb4 COLLATE = utf8mb4_0900_ai_ci
  COMMENT = '库存流水溯源：调整记账来源表';


-- ============================================================================
-- 物理性能优化：二级 B+Tree 索引设计（对照 Lecture 9 与第 1 章 1.6.3 高频查询场景）
-- 说明：InnoDB 已为主键自动建立聚集索引，为 UNIQUE (AK) 与 FK 自动建立二级索引；
--       以下 20 条联合索引/覆盖索引针对验卡、FEFO选仓、派生聚合视图及正反向批次追溯专门设计。
-- ============================================================================

-- [索引 01] 加速场景：F01 门店/线上扫码验卡，以及按主卡会员号检索名下全部主卡与亲友卡状态
CREATE INDEX idx_card_member_status
    ON member_card (member_id, card_status, activation_status);

-- [索引 02] 加速场景：F08/F10 线上 App 按品类筛选上架商品（online_saleable=1）
CREATE INDEX idx_sku_category_online
    ON product_sku (category, online_saleable);

-- [索引 03] 加速场景：F10 线上选仓按 FEFO（先到期先出）排序锁定商品批次，以及临期批次扫描
CREATE INDEX idx_batch_sku_expiry
    ON product_batch (sku_id, expiry_date);

-- [索引 04] 加速场景：F10/F18 按库存地点快速过滤“正常可售/临期预警”批次库存
CREATE INDEX idx_bi_location_status
    ON batch_inventory (location_id, batch_status);

-- [索引 05] 覆盖索引（Covering Index）：v_batch_inventory_available 按库存项汇总“有效”预占量，无需回表
CREATE INDEX idx_res_item_status_qty
    ON stock_reservation (stock_item_id, reservation_status, reserved_qty);

-- [索引 06] 加速场景：核心演示链“问题批次正向追溯”——由库存项号直接定位全部受影响销售订单号
CREATE INDEX idx_sba_item_order
    ON sales_batch_allocation (stock_item_id, order_no);

-- [索引 07] 加速场景：F27 会员无小票到店退货按卡号+时间倒序查历史订单，及会员复购率分析
CREATE INDEX idx_order_card_time
    ON sales_order (card_no, ordered_at);

-- [索引 08] 加速场景：F32 运营经理按履约地点（门店/云仓）、日期区间与订单状态统计渠道营收
CREATE INDEX idx_order_loc_time_status
    ON sales_order (fulfill_location_id, ordered_at, order_status);

-- [索引 09] 加速场景：F32 按 SKU 统计历史销量与关联订单行退货率
CREATE INDEX idx_soi_sku_order
    ON sales_order_item (sku_id, order_no);

-- [索引 10] 覆盖索引：v_order_summary 实时汇总每笔订单“支付成功”实收金额，防回表I/O
CREATE INDEX idx_pay_order_status_amt
    ON payment_record (order_no, payment_status, amount);

-- [索引 11] 覆盖索引：R14/3.5 退款事务校验同一原支付流水的累计“退款成功/处理中”金额不超原支付额
CREATE INDEX idx_refund_pay_status_amt
    ON refund_record (payment_txn_no, refund_status, amount);

-- [索引 12] 覆盖索引：v_return_summary 实时汇总每张退货单的成功退款总额
CREATE INDEX idx_refund_return_status_amt
    ON refund_record (return_no, refund_status, amount);

-- [索引 13] 加速场景：F22/C07 查询某原销售订单下所有未完结/已结算退货单，推进订单退货状态机
CREATE INDEX idx_ro_order_status
    ON return_order (order_no, return_status);

-- [索引 14] 覆盖索引：v_po_item_received 按采购行标识汇总 line_result='合格' 的已收数量
CREATE INDEX idx_gri_poitem_result_qty
    ON goods_receipt_item (po_item_id, line_result, received_qty);

-- [索引 15] 加速场景：核心演示链“问题批次反向追溯”——由建档批次号直接反查实收明细与验收单
CREATE INDEX idx_gri_created_batch
    ON goods_receipt_item (created_batch_no);

-- [索引 16] 加速场景：按库存项与时间轴核对单批次库存变动明细账（1000条/日高频增长表）
CREATE INDEX idx_ledger_item_time
    ON stock_ledger (stock_item_id, occurred_at);

-- [索引 17] 加速场景：F32 按日期区间与变动类型（收货入库/销售出库/报损等）出具日度库存流水报表
CREATE INDEX idx_ledger_time_type
    ON stock_ledger (occurred_at, change_type);

-- [索引 18] 加速场景：F19 采购下单触发器快速校验供应商是否存在“审核通过”且未过期的资质
CREATE INDEX idx_qual_supplier_valid
    ON supplier_qualification (supplier_id, review_result, valid_until);

-- [索引 19] 加速场景：F19 按 SKU 与日期检索当前有效供货协议及合规签约供应商
CREATE INDEX idx_agree_sku_date
    ON supply_agreement (sku_id, effective_date, termination_date);

-- [索引 20] 加速场景：F18 补货扫描防重复生成同一（地点, SKU）的“待处理”提醒，及岗位人员校验
CREATE INDEX idx_alert_loc_sku_status
    ON replenishment_alert (location_id, sku_id, alert_status);

-- ============================================================================
-- DDL 脚本结束（共 40 张基础表 + 20 条业务二级索引）
-- ============================================================================
