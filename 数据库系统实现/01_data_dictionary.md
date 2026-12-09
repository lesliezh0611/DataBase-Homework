# 数据字典（Data Dictionary）

> **编制规范**　遵循 [Lecture 7 第 18–21 页](../Lecture%207%20-%20数据库设计与ER模型%287%29.pdf#page=18)的数据字典定义规范（**数据结构描述 3 要素** + **数据项描述 8 要素**，以结构化表格组织），完整映射[第 3 章 逻辑结构设计](../逻辑结构设计/第3章-逻辑结构设计.md)第 3.2 节的 **6 大业务主题、40 张基础表（共 208 个物理数据项）**及第 3.4 节的 **11 个核心实时派生数据项**，并已在 MySQL 8.x（`utf8mb4` / `utf8mb4_0900_ai_ci` / `InnoDB`）实机建表核验一致。

---

## 一、基于第 1 章 1.6.3 节数据规模的类型与长度选型依据

按照[第 1 章 需求分析（整合版）](../需求分析/第1章-需求分析（整合版）.md)第 1.6.3 节对“**一个城市、一个门店、两个云仓**”原型运营规模的测算，结合 [Lecture 5](../../Lecture%205%20-%20SQL数据定义%287%29.pdf) 的存储开销原则，本库在 MySQL 8.0 下的物理数据类型与长度选型依据汇总如下：

| 业务对象与第 1 章规模估算 | 年增量 / 5年累计估算 | MySQL 物理类型选型 | 选型理由与存储/性能考量 |
| :--- | :--- | :--- | :--- |
| **库存地点**（1 店 + 2 仓）、**配送区域**（同城片区）、**员工**（各岗数十人）、**供应商/厂商**（数十至数百） | 静态/低频主档（< 10³ 行） | `VARCHAR(16)` | 采用带业务语义前缀的编码（如 `ST001`、`WH001`、`EMP001`、`SUP001`），上限 16 字符足以容纳城市扩展编码且索引紧凑。 |
| **会员**（2,000 户）、**会员卡**（2,600 张）、**非会员购买人**、**商品 SKU**（500 个，线上约 300 个） | 中频主档（10³ ~ 10⁴ 行） | `VARCHAR(16)` ~ `VARCHAR(20)` | 会员号 `M00001`、卡号 `SC800001`、商品 `SKU00001` 长度可变但格式规整；相比固定宽字符更节省 B+Tree 二级索引页空间。 |
| **供应商统一社会信用代码**（法定 18 位定长编码） | 低频唯一主档 | `CHAR(18)` | 严格遵循 `Lecture 5` “长度完全固定时优先选 `CHAR`”原则，无额外长度字节开销，配合 `CHAR_LENGTH = 18` 检查约束。 |
| **商品批次**（1,000 批/年）、**采购单**（5 单/周）、**验收单**（8 单/周）、**退货单**（5 单/日） | 1,800 ~ 3,000 行/年（5 年 < 2×10⁴ 行） | 单号 `VARCHAR(24)`，批次号 `VARCHAR(28)` | 支持“业务前缀 + 8 位日期 + 流水序号”（如 `PO2026120101`、`B20261201_MILK_A`），直观可读且方便按前缀范围检索。 |
| **销售订单**（门店 20/日 + 线上 300/日 = 320 单/日）、**支付记录** | 约 **11.68 万行/年**（5 年约 58.4 万行） | 单号 `VARCHAR(24)`，支付流水 `VARCHAR(28)` | 容纳高并发时间戳流水号（如 `SO202612050002`、`PAY202612050002`），作为 InnoDB 聚集索引键顺序递增写入，减少页分裂。 |
| **订单明细**（日均 320×4 = 1,280 行/日）、**库存流水**（约 **1,000 条/日**）及 **4 个跨表引用单列备选键 AK**（`po_item_id`、`stock_item_id`、`allocation_id`、`return_item_id`） | 明细约 **46.7 万行/年**、流水约 **36.5 万行/年**（5 年近 200 万行） | `BIGINT AUTO_INCREMENT`（8 字节） | 高频流水主键与跨表代理备选键（AK）采用 8 字节自增整数：一是彻底杜绝多年运行或回滚跳号后的整数溢出风险；二是子表（如 4 张流水溯源表、库存预占、退款分摊）引用 8 字节整型外键比引用多列复合字符键节省 60% 以上索引体积。 |
| **商品库存件数、订单/采购/验收/退货数量、保质期天数** | 单笔 1 ~ 10⁵ 件 | `INT`（4 字节） | 范围 ±21.47 亿，足以覆盖仓储式大宗收发货与门店 8 万件库容上限，配合 `CHECK (> 0)` 或 `CHECK (>= 0)` 杜绝非法负值。 |
| **商品会员价/非会员价、成交单价快照、运费、缴费/支付/退款/分摊金额** | 单笔 0.00 ~ 99,999,999.99 元 | `DECIMAL(10,2)` | 严格遵循 `Lecture 5` 财务精确数值规范，定点存储精确到“分”，彻底规避 `FLOAT/DOUBLE` 二进制浮点舍入误差导致的退款分摊对账不平。 |
| **布尔业务开关**（`online_saleable`、`member_only`） | 二值 `{0, 1}` | `TINYINT(1)` | 仅占 1 字节，配合 `CHECK (col IN (0, 1))` 实现严谨的二值逻辑校验。 |
| **业务周期/效期** vs **交易事件时间戳** | 全库时间轴 | `DATE`（3 字节） / `DATETIME`（5 字节） | 会籍起止日、生产日、到期日、资质有效期、协议生效/终止日仅需精确到“日”，选用 3 字节 `DATE`；下单、支付、验收、预占、流水、退款须还原先后时序，选用 `DATETIME`（范围至 9999 年，不受 `TIMESTAMP` 2038 年上限影响）。 |

---

## 二、数据结构描述总览（40 张基础表，对应 Lecture 7 第 20 页）

按 `Lecture 7` 第 20 页规范：**数据结构描述 ＝ ｛数据结构名，含义说明，组成：｛数据项或数据结构｝｝**。下表把 40 张基础表与[第 1 章数据流程图](../需求分析/第1章-需求分析（整合版）.md)第 1.5 节的存储 `D1–D15`、[第 3 章关系模式清单](../逻辑结构设计/第3章-逻辑结构设计.md)第 3.2 节对应起来。

| 序号 | 所属主题 | 数据结构名（中文） | 物理表名（英文 `snake_case`） | 对应 DFD 存储 | 含义说明 | 组成（全部物理数据项） | 键约束概览 |
| :---: | :--- | :--- | :--- | :---: | :--- | :--- | :--- |
| 1 | 地点与会籍 | **库存地点** | `inventory_location` | D4 | 仓储式商超持有实物库存或受理现场业务的物理节点超类（ISA父表），统一管理门店与云仓的公共位置及温层能力。 | 地点编号、地点名称、地址、存储条件（共 4 项） | PK(location_id) |
| 2 | 地点与会籍 | **门店** | `store` | D4 | 库存地点的ISA子表之一，专司线下持卡收银结账、现场办卡续费受理与到店退货查验。 | 地点编号、营业时间、库存上限（共 3 项） | PK+FK(location_id -> inventory_location) |
| 3 | 地点与会籍 | **云仓** | `cloud_warehouse` | D4 | 库存地点的ISA子表之二，专司线上App订单的前置备货、库存预占、拣货出库与即时配送履约。 | 地点编号、履约时段、库容（共 3 项） | PK+FK(location_id -> inventory_location) |
| 4 | 地点与会籍 | **员工** | `employee` | E6/基础资料 | 商超内部操作人员档案，按所属地点与9类岗位划分职责，决定第4章数据库角色与经办追责边界。 | 工号、姓名、岗位、所属地点编号（共 4 项） | PK(employee_id), FK(location_id) |
| 5 | 地点与会籍 | **会员** | `member` | D1 | 付费会籍账户主体，挂载一主多亲友卡及历次续费会籍周期。 | 会员号、姓名、手机号、注册渠道、会籍状态（共 5 项） | PK(member_id) |
| 6 | 地点与会籍 | **会员卡** | `member_card` | D1 | 会员名下的实体/电子凭证（含主卡与亲友卡），是门店结账、线上会员下单与会籍缴费的实际用卡载体。 | 卡号、会员号、卡类型、持卡人姓名、与主卡关系、持卡人手机号、卡状态、激活状态（共 8 项） | PK(card_no), FK(member_id) |
| 7 | 地点与会籍 | **缴费记录** | `membership_payment` | D2 | 门店现场受理办卡或续费的资金收款凭证，外键仅指向门店子表并与会籍周期呈1:1强制对应。 | 缴费单号、卡号、门店编号、经办工号、缴费类型、金额、缴费时间（共 7 项） | PK(payment_no), FK(card_no, store_id, handler_id) |
| 8 | 地点与会籍 | **会籍周期** | `membership_period` | D1 | 依附于会员的弱实体，记录每次办卡或续费开通的有效起止区间，保留完整历史周期且同会员区间不重叠。 | 会员号、周期起、周期止、会籍类型、缴费单号（共 5 项） | PK(member_id, period_start), AK+FK(payment_no) |
| 9 | 商品与供货 | **商品 SKU** | `product_sku` | D3 | 商超标准单品主档，定义规格、标准存储条件（温层）、保质期、会员/非会员双价格、销售限制及补货阈值。 | SKU、品名、品类、规格、存储条件、保质期天数、会员价、非会员价、可线上销售、仅会员可购、补货阈值（共 11 项） | PK(sku_id) |
| 10 | 商品与供货 | **生产厂商** | `manufacturer` | D12 | 商品实际生产制造企业主档，与贸易签约供应商解耦，用于商品批次源头许可证与产地质量追溯。 | 厂商编号、名称、生产许可证号、产地（共 4 项） | PK(manufacturer_id) |
| 11 | 商品与供货 | **商品批次** | `product_batch` | D5 | 同一SKU由特定生产厂商在同一生产日产出的批次档案，是全链路库存管理与质量正反向追溯的核心锚点。 | 批次号、SKU、厂商编号、生产日期、到期日（共 5 项） | PK(batch_no), FK(sku_id, manufacturer_id) |
| 12 | 商品与供货 | **供应商** | `supplier` | D12 | 与商超签订供货协议并承接采购单的供货合作方主档，以18位统一社会信用代码作为备选键。 | 供应商编号、名称、统一社会信用代码、准入状态、结算方式（共 5 项） | PK(supplier_id), AK(credit_code) |
| 13 | 商品与供货 | **供应商供货品类** | `supplier_category` | D12 | 将供应商多值属性“供货品类”按1NF拆分的原子关系表，记录供应商准入经营的商品大类。 | 供应商编号、品类（共 2 项） | PK(supplier_id, category), FK(supplier_id) |
| 14 | 商品与供货 | **资质** | `supplier_qualification` | D12 | 供应商持有的法定经营与冷链检疫证照记录，采购下单前须核验其审核结果与有效期。 | 资质编号、供应商编号、证件类型、有效期至、审核结果（共 5 项） | PK(qualification_id), FK(supplier_id) |
| 15 | 商品与供货 | **供货协议** | `supply_agreement` | D12 | 供应商与商品SKU之间的多对多签约关系表，将生效日纳入复合主键以保留续签历史并防有效期重叠。 | 供应商编号、SKU、生效日、终止日（共 4 项） | PK(supplier_id, sku_id, effective_date), FK(supplier_id, sku_id) |
| 16 | 采购与验收 | **采购单** | `purchase_order` | D13 | 采购员向已准入且资质有效供应商下达的补货订购单头，锁定目标收货库存地点。 | 采购单号、供应商编号、目标地点编号、采购工号、下单时间、单据状态（共 6 项） | PK(po_no), FK(supplier_id, target_location_id, purchaser_id) |
| 17 | 采购与验收 | **采购明细** | `purchase_order_item` | D13 | 依附于采购单的弱实体，记录单内各行订购SKU与采购数量，设单列备选键po_item_id供实收明细简洁引用。 | 采购单号、行号、采购行标识、SKU、采购数量（共 5 项） | PK(po_no, line_no), AK(po_item_id), FK(po_no, sku_id) |
| 18 | 采购与验收 | **验收单** | `goods_receipt` | D13 | 供应商交货时的现场到货验收单头，支持同一张采购单分多批次到货产生多张验收单。 | 验收单号、采购单号、实收地点编号、验收工号、验收时间、验收结果（共 6 项） | PK(receipt_no), FK(po_no, received_location_id, inspector_id) |
| 19 | 采购与验收 | **实收明细** | `goods_receipt_item` | D13 | 依附于验收单的弱实体，保留随货来货批号与现场实测存储条件快照，合格行关联建档批次入库，拒收行留存证据。 | 验收单号、行号、采购行标识、来货批号、实收数量、实测存储条件、行验收结果、建档批次号（共 8 项） | PK(receipt_no, line_no), FK(receipt_no, po_item_id, created_batch_no?) |
| 20 | 采购与验收 | **补货提醒** | `replenishment_alert` | D15 | 当某地点某SKU可售量跌破补货阈值时生成的预警记录，固化触发瞬间的可售量快照与阈值快照。 | 提醒号、地点编号、SKU、可售量快照、阈值快照、生成时间、提醒状态、采购单号（共 8 项） | PK(alert_id), FK(location_id, sku_id, po_no?) |
| 21 | 销售与履约 | **非会员购买人** | `guest_buyer` | D8 | 课程原型设定下通过App按非会员价线上下单的非会员顾客档案，与会员体系物理隔离。 | 购买人编号、姓名、手机号（共 3 项） | PK(buyer_id) |
| 22 | 销售与履约 | **配送区域** | `delivery_zone` | D4 | 同城即时配送划分的地理网格片区，用于校验线上收货地址是否超区及匹配候选履约云仓。 | 区域编号、城市、范围描述（共 3 项） | PK(zone_id) |
| 23 | 销售与履约 | **云仓覆盖** | `warehouse_coverage` | D4 | 云仓与配送区域的多对多联系表，外键严格指向云仓子表，界定各云仓可承接的极速达空间范围。 | 云仓编号、区域编号（共 2 项） | PK(warehouse_id, zone_id), FK(warehouse_id, zone_id) |
| 24 | 销售与履约 | **销售订单** | `sales_order` | D8 | 统一承载线下门店结账与线上云仓下单的交易主单据，遵循C08身份XOR约束与“存地址/运费快照、算渠道/实收派生”原则。 | 订单号、卡号、购买人编号、履约地点编号、区域编号、收银工号、下单时间、运费、收货地址快照、订单状态（共 10 项） | PK(order_no), FK(card_no?, buyer_id?, fulfill_location_id, zone_id?, cashier_id?) |
| 25 | 销售与履约 | **订单明细** | `sales_order_item` | D8 | 依附于销售订单的弱实体，持久化交易瞬间的成交单价快照（deal_price），不冗余存储已退数量与已退金额。 | 订单号、行号、SKU、数量、成交单价（共 5 项） | PK(order_no, line_no), FK(order_no, sku_id) |
| 26 | 销售与履约 | **支付记录** | `payment_record` | D9 | 销售订单的收款流水凭证，支持订单实收金额实时汇总以及后续售后退货按原支付流水原路退回。 | 支付流水号、订单号、支付方式、金额、支付时间、支付状态（共 6 项） | PK(payment_txn_no), FK(order_no) |
| 27 | 销售与履约 | **配送单** | `delivery_order` | D11 | 线上订单拣货出库后交接给即时配送骑手的履约单据，以订单号为非空唯一备选键实现与销售订单1:0..1关联。 | 配送单号、订单号、配送商、配送员、配送状态、送达时间（共 6 项） | PK(delivery_no), AK+FK(order_no) |
| 28 | 销售与履约 | **库存预占** | `stock_reservation` | D6 | 依附于线上订单明细与批次库存的弱实体，管控“下单预占、取消释放、出库转已扣减”三态生命周期。 | 订单号、行号、库存项号、预占数量、预占状态、预占时间（共 6 项） | PK(order_no, line_no, stock_item_id), FK((order_no,line_no), stock_item_id) |
| 29 | 销售与履约 | **实际销售批次** | `sales_batch_allocation` | D10 | 记录每条订单明细实际从哪些库存项（地点+批次）出货及对应数量，支持多批次凑单与售后精确按批次退货追溯。 | 订单号、行号、库存项号、销售分摊号、售出数量（共 5 项） | PK(order_no, line_no, stock_item_id), AK(allocation_id), FK((order_no,line_no), stock_item_id) |
| 30 | 退货与退款 | **退货单** | `return_order` | D14 | 凭原销售订单发起的线上/线下售后退货主单，统一记录退货原因、审核或现场查验结论、驳回说明与签收时间。 | 退货单号、原订单号、接收地点编号、查验工号、申请时间、原因、审核或查验结果、驳回原因、签收时间、退货状态（共 10 项） | PK(return_no), FK(order_no, receive_location_id?, inspector_id?) |
| 31 | 退货与退款 | **退货明细** | `return_item` | D14 | 依附于退货单的弱实体，通过销售分摊号直连原售出批次，记录申请数量、核准数量、质检结果与实物处置方式。 | 退货单号、退货行号、退货行标识、销售分摊号、申请数量、核准数量、质检结果、处置方式、处置时间（共 9 项） | PK(return_no, return_line_no), AK(return_item_id), FK(return_no, allocation_id) |
| 32 | 退货与退款 | **退款记录** | `refund_record` | D9 | 售后专员审核质检完成后向原支付流水发起的原路退款资金凭证，受多重累计退款上限约束。 | 退款单号、退货单号、原支付流水号、退款工号、金额、退款时间、退款状态（共 7 项） | PK(refund_no), FK(return_no, payment_txn_no, refund_operator_id) |
| 33 | 退货与退款 | **退款分摊** | `refund_allocation` | D9/D14 | 精细化财务对账表，记录每笔退款记录分摊到各条退货明细行的具体金额，支撑订单行已退金额无膨胀聚合。 | 退款单号、退货行标识、分摊金额（共 3 项） | PK(refund_no, return_item_id), FK(refund_no, return_item_id) |
| 34 | 库存与溯源 | **批次库存** | `batch_inventory` | D6 | 按（库存地点，商品批次）双维粒度设立的实物库存台账（弱实体），仅持久化实物在库量，设单列备选键stock_item_id。 | 地点编号、批次号、库存项号、在库量、批次状态（共 5 项） | PK(location_id, batch_no), AK(stock_item_id), FK(location_id, batch_no) |
| 35 | 库存与溯源 | **库存调整单** | `stock_adjustment` | D6/D7 | 库存管理员执行周期盘点（盘盈/盘亏）或日常巡检报损的正式审批业务凭证。 | 调整单号、地点编号、执行工号、调整类型、调整原因、调整时间（共 6 项） | PK(adjustment_no), FK(location_id, operator_id) |
| 36 | 库存与溯源 | **库存流水** | `stock_ledger` | D7 | 驱动实物在库量增减的不可篡改原子流水账（预计1,000条/日），不设稀疏可空外键，由4张溯源子表承接来源。 | 流水号、库存项号、变动类型、变动数量、发生时间（共 5 项） | PK(ledger_id), FK(stock_item_id) |
| 37 | 库存与溯源 | **销售记账来源** | `ledger_src_sale` | D7 | 库存流水四路溯源子表之一，将“销售出库”流水1:1绑定至来源销售订单。 | 流水号、订单号（共 2 项） | PK+FK(ledger_id), FK(order_no) |
| 38 | 库存与溯源 | **收货记账来源** | `ledger_src_receipt` | D7 | 库存流水四路溯源子表之二，将“收货入库”流水1:1绑定至来源合格实收明细行。 | 流水号、验收单号、行号（共 3 项） | PK+FK(ledger_id), FK(receipt_no, line_no) |
| 39 | 库存与溯源 | **退货记账来源** | `ledger_src_return` | D7 | 库存流水四路溯源子表之三，通过备选键return_item_id将“退货入库/退货报损”流水绑定至退货明细行。 | 流水号、退货行标识（共 2 项） | PK+FK(ledger_id), FK(return_item_id) |
| 40 | 库存与溯源 | **调整记账来源** | `ledger_src_adjustment` | D7 | 库存流水四路溯源子表之四，将“盘盈/盘亏/报损”流水1:1绑定至来源库存调整单。 | 流水号、调整单号（共 2 项） | PK+FK(ledger_id), FK(adjustment_no) |

---

## 三、分主题数据结构与数据项 8 要素详表（208 个物理数据项全集）

> **字段列说明（严格对齐 Lecture 7 第 19–21 页数据项描述 8 要素）**：
> 1. **数据项名**：第 3 章关系模式标准中文属性名；2. **别名**：MySQL 物理表英文列名（`snake_case`）；3. **数据项含义说明**：业务定义与快照性质；4. **数据类型** & 5. **长度/精度**：MySQL 8.0 精确类型与字节/字符宽度；补充物理列属性 **可空/默认值**；6. **取值范围** & 7. **取值含义**：域约束、编码规则与枚举业务释义；8. **与其他数据项的逻辑关系**：主键（PK）、非空唯一备选键（AK）、外键参照（FK）、表内检查约束（CHECK）及跨表触发器/派生关系。

### 3.1.1 地点与会籍

#### 表 1：库存地点（`inventory_location`）

- **数据结构名**：库存地点（英文物理表名：`inventory_location`，对应 DFD 数据存储：D4）
- **含义说明**：仓储式商超持有实物库存或受理现场业务的物理节点超类（ISA父表），统一管理门店与云仓的公共位置及温层能力。
- **组成**：｛地点编号(`location_id`)，地点名称(`location_name`)，地址(`address`)，存储条件(`storage_condition`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **地点编号** | `location_id` | 唯一标识一个门店或云仓物理节点 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 'ST001'~'ST999' 或 'WH001'~'WH999' | 前缀ST代表线下门店，WH代表线上履约云仓，后跟3位序号 | PK；被 store、cloud_warehouse、employee、purchase_order、goods_receipt、replenishment_alert、sales_order、return_order、batch_inventory、stock_adjustment 引用 |
| **地点名称** | `location_name` | 库存地点的对外标准营业或仓储名称 | `VARCHAR` | 60 | 非空 (NOT NULL) / 无默认 | 1~60个Unicode字符 | 城市+商圈+门店/云仓全称 | 完全函数依赖于 location_id |
| **地址** | `address` | 库存地点所在的详细街道门牌地址 | `VARCHAR` | 200 | 非空 (NOT NULL) / 无默认 | 1~200个Unicode字符 | 省市区街道门牌描述 | 完全函数依赖于 location_id |
| **存储条件** | `storage_condition` | 该地点配备的冷链与常温仓储能力等级 | `VARCHAR` | 30 | 非空 (NOT NULL) / 无默认 | {'常温','常温/冷藏','常温/冷藏/冷冻'} | 能力逐级包含：如'常温/冷藏'可存放常温与冷藏SKU，不可存放冷冻SKU | CHECK(chk_inv_loc_storage)；经 fn_storage_compatible 与 product_sku.storage_condition 校验选仓及收货 |

#### 表 2：门店（`store`）

- **数据结构名**：门店（英文物理表名：`store`，对应 DFD 数据存储：D4）
- **含义说明**：库存地点的ISA子表之一，专司线下持卡收银结账、现场办卡续费受理与到店退货查验。
- **组成**：｛地点编号(`location_id`)，营业时间(`business_hours`)，库存上限(`stock_capacity`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **地点编号** | `location_id` | 标识该门店对应的库存地点编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 inventory_location 且不在 cloud_warehouse 中 | 与父表共享同一地点编码（如 ST001） | PK + FK -> inventory_location(location_id)；与 cloud_warehouse 互斥（trg_store_bi_isa）；被 membership_payment.store_id 引用 |
| **营业时间** | `business_hours` | 门店每日对外迎客与收银时段 | `VARCHAR` | 40 | 非空 (NOT NULL) / 无默认 | 格式如 '08:00-22:00'（1~40字符） | 起止时刻字符串 | 门店子类特有属性 |
| **库存上限** | `stock_capacity` | 门店货架与后仓可容纳的最大商品总件数 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 正整数（> 0，原型取 80000） | 单位：标准销售件 | CHECK(stock_capacity > 0) |

#### 表 3：云仓（`cloud_warehouse`）

- **数据结构名**：云仓（英文物理表名：`cloud_warehouse`，对应 DFD 数据存储：D4）
- **含义说明**：库存地点的ISA子表之二，专司线上App订单的前置备货、库存预占、拣货出库与即时配送履约。
- **组成**：｛地点编号(`location_id`)，履约时段(`fulfillment_window`)，库容(`storage_capacity`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **地点编号** | `location_id` | 标识该云仓对应的库存地点编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 inventory_location 且不在 store 中 | 与父表共享同一地点编码（如 WH001、WH002） | PK + FK -> inventory_location(location_id)；与 store 互斥（trg_warehouse_bi_isa）；被 warehouse_coverage.warehouse_id 引用 |
| **履约时段** | `fulfillment_window` | 云仓每日接单拣货与极速达出库时段 | `VARCHAR` | 40 | 非空 (NOT NULL) / 无默认 | 格式如 '07:00-23:00'（1~40字符） | 起止时刻字符串 | 云仓子类特有属性 |
| **库容** | `storage_capacity` | 云仓立体货架与冷库可容纳的最大商品总件数 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 正整数（> 0，原型 18000~25000） | 单位：标准销售件 | CHECK(storage_capacity > 0) |

#### 表 4：员工（`employee`）

- **数据结构名**：员工（英文物理表名：`employee`，对应 DFD 数据存储：E6/基础资料）
- **含义说明**：商超内部操作人员档案，按所属地点与9类岗位划分职责，决定第4章数据库角色与经办追责边界。
- **组成**：｛工号(`employee_id`)，姓名(`employee_name`)，岗位(`position`)，所属地点编号(`location_id`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **工号** | `employee_id` | 唯一标识商超内部一名在职员工 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 'EMP001'~'EMP9999' | 前缀EMP加3~4位顺序号 | PK；被缴费、采购、验收、收银、退货查验、退款、盘损等7处经办外键引用 |
| **姓名** | `employee_name` | 员工真实姓名 | `VARCHAR` | 40 | 非空 (NOT NULL) / 无默认 | 1~40个字符 | 中文或英文姓名 | 完全函数依赖于 employee_id |
| **岗位** | `position` | 员工担任的内部业务职责岗位 | `VARCHAR` | 30 | 非空 (NOT NULL) / 无默认 | {'会籍业务员','门店收银员','云仓拣货出库员','库存管理员','采购员','收货验收员','售后专员','运营经理','系统管理员'} | 9类标准岗位，直接映射第4章数据库角色并受各业务触发器核验 | CHECK(chk_employee_position)；决定可执行哪些单据操作 |
| **所属地点编号** | `location_id` | 员工编制归属的门店或云仓 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 inventory_location.location_id | 如收银员归属ST001、拣货员归属WH001 | FK -> inventory_location(location_id)；触发器校验经办人归属地点与业务发生地点一致 |

#### 表 5：会员（`member`）

- **数据结构名**：会员（英文物理表名：`member`，对应 DFD 数据存储：D1）
- **含义说明**：付费会籍账户主体，挂载一主多亲友卡及历次续费会籍周期。
- **组成**：｛会员号(`member_id`)，姓名(`member_name`)，手机号(`phone`)，注册渠道(`register_channel`)，会籍状态(`membership_status`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **会员号** | `member_id` | 唯一标识一个山姆会籍账户 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 'M00001'~'M999999' | 前缀M加5~6位序号（年规模约2,000户） | PK；被 member_card.member_id 与 membership_period.member_id 引用 |
| **姓名** | `member_name` | 主卡开户会员姓名 | `VARCHAR` | 40 | 非空 (NOT NULL) / 无默认 | 1~40个字符 | 自然人姓名（允许同名，不假定唯一） | 完全函数依赖于 member_id |
| **手机号** | `phone` | 主卡会员联系手机号码 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | 11位数字字符串（1~20字符） | 用于通知与身份核对（不额外假定全局唯一） | 完全函数依赖于 member_id；允许会籍业务员列级 UPDATE |
| **注册渠道** | `register_channel` | 首次建立会籍档案的受理渠道 | `VARCHAR` | 20 | 非空 (NOT NULL) / 默认 `门店现场` | {'门店现场','线上辅助登记'} | 本期原型办卡收费统一在门店，默认'门店现场' | CHECK(chk_member_channel) |
| **会籍状态** | `membership_status` | 会籍账户当前的总体资格状态 | `VARCHAR` | 20 | 非空 (NOT NULL) / 默认 `有效` | {'有效','已过期','冻结','注销'} | '有效'且当日落在会籍周期内方可购物结账 | CHECK(chk_member_status)；参与 fn_is_card_valid 验卡判定 |

#### 表 6：会员卡（`member_card`）

- **数据结构名**：会员卡（英文物理表名：`member_card`，对应 DFD 数据存储：D1）
- **含义说明**：会员名下的实体/电子凭证（含主卡与亲友卡），是门店结账、线上会员下单与会籍缴费的实际用卡载体。
- **组成**：｛卡号(`card_no`)，会员号(`member_id`)，卡类型(`card_type`)，持卡人姓名(`holder_name`)，与主卡关系(`relation_to_primary`)，持卡人手机号(`holder_phone`)，卡状态(`card_status`)，激活状态(`activation_status`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **卡号** | `card_no` | 唯一标识一张主卡或亲友卡 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | 'SC800001'~'SC999999' | 前缀SC加6位卡号（规模约2,600张） | PK；被 membership_payment.card_no 与 sales_order.card_no 引用 |
| **会员号** | `member_id` | 该卡归属的会籍账户编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 member.member_id | 主卡与亲友卡共享同一 member_id 及其会籍周期 | FK -> member(member_id) |
| **卡类型** | `card_type` | 区分主卡或附属亲友卡 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'主卡','亲友卡'} | 每户1张主卡，可绑定亲友卡 | CHECK(chk_card_type)；与 relation_to_primary 联合约束 |
| **持卡人姓名** | `holder_name` | 该张卡实际持有人姓名 | `VARCHAR` | 40 | 非空 (NOT NULL) / 无默认 | 1~40个字符 | 主卡同会员姓名，亲友卡为亲友本人姓名 | 支撑订单级追踪“同一会籍下究竟谁在买” |
| **与主卡关系** | `relation_to_primary` | 持卡人与主卡会员的社会关系 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | 主卡为'本人'；亲友卡∈{'配偶','父母','子女','亲友'} | 用于门店会籍台核验亲友卡绑定资格 | CHECK(chk_card_relation) 保证卡类型与关系严格匹配 |
| **持卡人手机号** | `holder_phone` | 该持卡人本人联系电话 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | 1~20个字符 | 质量问题批次正向追溯时直接联系实际购买持卡人 | 允许会籍业务员列级 UPDATE |
| **卡状态** | `card_status` | 卡片物理/风控可用状态 | `VARCHAR` | 20 | 非空 (NOT NULL) / 默认 `正常` | {'正常','挂失','停用','注销'} | 仅'正常'卡可通过 fn_is_card_valid 验卡 | CHECK(chk_card_status) |
| **激活状态** | `activation_status` | 亲友卡或新卡实名激活进度 | `VARCHAR` | 20 | 非空 (NOT NULL) / 默认 `已激活` | {'待激活','已激活'} | 仅'已激活'卡可用于门店收银或线上下单 | CHECK(chk_card_activation) |

#### 表 7：缴费记录（`membership_payment`）

- **数据结构名**：缴费记录（英文物理表名：`membership_payment`，对应 DFD 数据存储：D2）
- **含义说明**：门店现场受理办卡或续费的资金收款凭证，外键仅指向门店子表并与会籍周期呈1:1强制对应。
- **组成**：｛缴费单号(`payment_no`)，卡号(`card_no`)，门店编号(`store_id`)，经办工号(`handler_id`)，缴费类型(`payment_type`)，金额(`amount`)，缴费时间(`paid_at`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **缴费单号** | `payment_no` | 唯一标识一笔会籍办卡或续费收款记录 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 'MP'+日期+序号（如 MP20260315001） | MP前缀+8位日期+3位流水号 | PK；被 membership_period.payment_no 唯一外键(1:1)引用 |
| **卡号** | `card_no` | 本次办理办卡或续费出示的会员卡号 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | 存在于 member_card.card_no | 须与新开通周期归属同一会员 | FK -> member_card(card_no)；由 trg_mperiod_bi_check 跨表核对同一会员 |
| **门店编号** | `store_id` | 受理本次会籍缴费的线下门店编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 store.location_id | 仅允许线下门店受理会籍缴费，云仓不可受理 | FK -> store(location_id)（ISA子类精确外键约束） |
| **经办工号** | `handler_id` | 办理收费的会籍业务员工号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 employee.employee_id | 岗位须为'会籍业务员'且归属该门店 | FK -> employee(employee_id)；trg_mpay_bi_check 校验岗位与地点 |
| **缴费类型** | `payment_type` | 区分新办/续费及会籍档次 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'新办普通会籍','续费普通会籍','新办卓越会籍','续费卓越会籍'} | 普通会籍260元/年，卓越会籍680元/年 | CHECK(chk_mpay_type) |
| **金额** | `amount` | 本次实收会籍费金额 | `DECIMAL` | 10,2 | 非空 (NOT NULL) / 无默认 | DECIMAL(10,2) > 0 | 单位：人民币元（精确到分） | CHECK(amount > 0) |
| **缴费时间** | `paid_at` | 收费入账时间戳 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 非空 (NOT NULL) / 无默认 | 合法 DATETIME | 精确到秒的交易时间 | 审计防删触发器 trg_mpay_bd_forbid 保护 |

#### 表 8：会籍周期（`membership_period`）

- **数据结构名**：会籍周期（英文物理表名：`membership_period`，对应 DFD 数据存储：D1）
- **含义说明**：依附于会员的弱实体，记录每次办卡或续费开通的有效起止区间，保留完整历史周期且同会员区间不重叠。
- **组成**：｛会员号(`member_id`)，周期起(`period_start`)，周期止(`period_end`)，会籍类型(`membership_type`)，缴费单号(`payment_no`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **会员号** | `member_id` | 该有效期周期归属的会员号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 member.member_id | 弱实体父主键部分 | PK1 + FK -> member(member_id) |
| **周期起** | `period_start` | 本期会籍生效起始日期 | `DATE` | 3字节 (YYYY-MM-DD) | 非空 (NOT NULL) / 无默认 | 合法 DATE | 新办为缴费当日；未过期续费为上期截止日次日 | PK2（弱实体部分键）；与 period_end 共同校验防重叠 |
| **周期止** | `period_end` | 本期会籍有效截止日期 | `DATE` | 3字节 (YYYY-MM-DD) | 非空 (NOT NULL) / 无默认 | 合法 DATE 且 > period_start | 通常为起始日起算满1年减1天 | CHECK(period_end > period_start)；trg_mperiod_bi_check 保证同会员周期不重叠 |
| **会籍类型** | `membership_type` | 本周期享受的会籍等级 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'普通会籍','卓越会籍'} | 允许续费时从普通会籍升级为卓越会籍 | CHECK(chk_mperiod_type) |
| **缴费单号** | `payment_no` | 开通本周期对应的唯一缴费单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 membership_payment.payment_no | 每一周期唯一对应一笔缴费（1:1） | AK(UNIQUE NOT NULL) + FK -> membership_payment(payment_no) |

### 3.1.2 商品与供货

#### 表 9：商品 SKU（`product_sku`）

- **数据结构名**：商品 SKU（英文物理表名：`product_sku`，对应 DFD 数据存储：D3）
- **含义说明**：商超标准单品主档，定义规格、标准存储条件（温层）、保质期、会员/非会员双价格、销售限制及补货阈值。
- **组成**：｛SKU(`sku_id`)，品名(`product_name`)，品类(`category`)，规格(`specification`)，存储条件(`storage_condition`)，保质期天数(`shelf_life_days`)，会员价(`member_price`)，非会员价(`non_member_price`)，可线上销售(`online_saleable`)，仅会员可购(`member_only`)，补货阈值(`reorder_threshold`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **SKU** | `sku_id` | 商品标准库存保有单位唯一编码 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 'SKU00001'~'SKU99999' | 前缀SKU加5位数字（原型规模约500个精选SKU） | PK；被批次、供货协议、采购明细、补货提醒、订单明细引用 |
| **品名** | `product_name` | 商品标准展示名称 | `VARCHAR` | 100 | 非空 (NOT NULL) / 无默认 | 1~100个字符 | 含品牌（如 Member's Mark）与品名 | 完全函数依赖于 sku_id |
| **品类** | `category` | 商品所属经营大类 | `VARCHAR` | 40 | 非空 (NOT NULL) / 无默认 | 如'乳品烘焙','生鲜肉禽','冷冻食品','粮油干货','酒水饮料','家居百货' | 与 supplier_category.category 对应 | 索引 idx_sku_category_online 首列 |
| **规格** | `specification` | 仓储式大包装净含量或件数规格 | `VARCHAR` | 60 | 非空 (NOT NULL) / 无默认 | 1~60个字符（如 '950ml*2瓶'） | 体现山姆大包装特征 | 完全函数依赖于 sku_id |
| **存储条件** | `storage_condition` | 商品要求的标准温层条件 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'常温','冷藏','冷冻'} | 决定可存放的地点及到货实测温层验收标准 | CHECK(chk_sku_storage)；不在商品批次表冗余该列以遵守3NF |
| **保质期天数** | `shelf_life_days` | 商品出厂标准保质天数 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 正整数（1~3650） | 单位：天 | CHECK(shelf_life_days > 0) |
| **会员价** | `member_price` | 当前生效的持卡会员单价 | `DECIMAL` | 10,2 | 非空 (NOT NULL) / 无默认 | DECIMAL(10,2) > 0 | 单位：元；门店结账与线上会员下单取此价写入成交快照 | CHECK(member_price > 0 AND non_member_price >= member_price) |
| **非会员价** | `non_member_price` | 当前生效的线上非会员购买单价 | `DECIMAL` | 10,2 | 非空 (NOT NULL) / 无默认 | DECIMAL(10,2) >= member_price | 单位：元；线上非会员下单取此价写入成交快照 | CHECK(non_member_price >= member_price) |
| **可线上销售** | `online_saleable` | 该SKU是否允许在App线上云仓售卖 | `TINYINT` | 1 | 非空 (NOT NULL) / 默认 `1` | {0, 1} | 1=可线上销售（约300个SKU），0=仅限线下门店现制/自提 | CHECK(online_saleable IN (0,1))；trg_soi_bi_check 拦截线上误购 |
| **仅会员可购** | `member_only` | 该SKU是否为会员专享商品 | `TINYINT` | 1 | 非空 (NOT NULL) / 默认 `0` | {0, 1} | 1=仅有效会员可购，0=线上非会员亦可按非会员价购买 | CHECK(member_only IN (0,1))；R04 拦截非会员购买 |
| **补货阈值** | `reorder_threshold` | 单地点触发补货提醒的安全库存下限 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 默认 `10` | 非负整数（>= 0，默认 10） | 可售量 < 该阈值时由加工5.2生成补货提醒并拍下阈值快照 | CHECK(reorder_threshold >= 0)；允许库存管理员列级 UPDATE |

#### 表 10：生产厂商（`manufacturer`）

- **数据结构名**：生产厂商（英文物理表名：`manufacturer`，对应 DFD 数据存储：D12）
- **含义说明**：商品实际生产制造企业主档，与贸易签约供应商解耦，用于商品批次源头许可证与产地质量追溯。
- **组成**：｛厂商编号(`manufacturer_id`)，名称(`manufacturer_name`)，生产许可证号(`production_license_no`)，产地(`origin`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **厂商编号** | `manufacturer_id` | 唯一标识一家生产制造厂商 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 'MFR001'~'MFR9999' | 前缀MFR加3~4位序号 | PK；被 product_batch.manufacturer_id 引用 |
| **名称** | `manufacturer_name` | 生产厂商工商注册名称 | `VARCHAR` | 100 | 非空 (NOT NULL) / 无默认 | 1~100个字符 | 企业全称（不额外假定唯一） | 完全函数依赖于 manufacturer_id |
| **生产许可证号** | `production_license_no` | 食品/工业产品生产许可证编号 | `VARCHAR` | 40 | 非空 (NOT NULL) / 无默认 | 如 'SC10533012700881'（1~40字符） | 国家市场监管SC证号，多厂区可能共用或变更故不设全局唯一 | 用于 v_batch_trace_backward 反向质量溯源 |
| **产地** | `origin` | 商品实际生产地行政区划 | `VARCHAR` | 60 | 非空 (NOT NULL) / 无默认 | 1~60个字符 | 省市县/保税区描述 | 完全函数依赖于 manufacturer_id |

#### 表 11：商品批次（`product_batch`）

- **数据结构名**：商品批次（英文物理表名：`product_batch`，对应 DFD 数据存储：D5）
- **含义说明**：同一SKU由特定生产厂商在同一生产日产出的批次档案，是全链路库存管理与质量正反向追溯的核心锚点。
- **组成**：｛批次号(`batch_no`)，SKU(`sku_id`)，厂商编号(`manufacturer_id`)，生产日期(`production_date`)，到期日(`expiry_date`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **批次号** | `batch_no` | 唯一标识一个商品生产/入库建档批次 | `VARCHAR` | 28 | 非空 (NOT NULL) / 无默认 | 如 'B20261201_MILK_A'（1~28字符） | 年约1,000个批次，编码含日期与品名缩写便于人工核验 | PK；被 batch_inventory.batch_no 与 goods_receipt_item.created_batch_no 引用 |
| **SKU** | `sku_id` | 该批次所属的商品SKU编码 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 product_sku.sku_id | 一个SKU可分多个批次生产到货 | FK -> product_sku(sku_id)；联合索引 idx_batch_sku_expiry 首列 |
| **厂商编号** | `manufacturer_id` | 该批次的实际生产厂商编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 manufacturer.manufacturer_id | 关联源头生产商 | FK -> manufacturer(manufacturer_id) |
| **生产日期** | `production_date` | 该批次商品的出厂生产日期 | `DATE` | 3字节 (YYYY-MM-DD) | 非空 (NOT NULL) / 无默认 | 合法 DATE | 精确到日 | 与 expiry_date 满足 CHECK(expiry_date >= production_date) |
| **到期日** | `expiry_date` | 该批次商品保质期截止日期 | `DATE` | 3字节 (YYYY-MM-DD) | 非空 (NOT NULL) / 无默认 | 合法 DATE >= production_date | 线上选仓按 expiry_date 升序执行 FEFO（先到期先出） | CHECK(chk_batch_dates)；过期批次自动排除在可售余额之外 |

#### 表 12：供应商（`supplier`）

- **数据结构名**：供应商（英文物理表名：`supplier`，对应 DFD 数据存储：D12）
- **含义说明**：与商超签订供货协议并承接采购单的供货合作方主档，以18位统一社会信用代码作为备选键。
- **组成**：｛供应商编号(`supplier_id`)，名称(`supplier_name`)，统一社会信用代码(`credit_code`)，准入状态(`admission_status`)，结算方式(`settlement_method`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **供应商编号** | `supplier_id` | 唯一标识一家签约供货商 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 'SUP001'~'SUP9999' | 前缀SUP加3~4位序号 | PK；被供货品类、资质、供货协议、采购单引用 |
| **名称** | `supplier_name` | 供应商企业全称 | `VARCHAR` | 100 | 非空 (NOT NULL) / 无默认 | 1~100个字符 | 签约法人名称 | 完全函数依赖于 supplier_id |
| **统一社会信用代码** | `credit_code` | 国家18位法人统一社会信用代码 | `CHAR` | 18 | 非空 (NOT NULL) / 无默认 | 定长18位大写字母与数字（CHAR(18)） | 全国唯一法人识别码 | AK(UNIQUE NOT NULL) + CHECK(CHAR_LENGTH=18) |
| **准入状态** | `admission_status` | 商超对供应商的合作准入评级 | `VARCHAR` | 20 | 非空 (NOT NULL) / 默认 `已准入` | {'待审核','已准入','暂停合作','已清退'} | 仅'已准入'供应商允许下达采购单（F19） | CHECK(chk_supplier_status)；trg_po_bi_check 强制核验 |
| **结算方式** | `settlement_method` | 约定的货款账期结算模式 | `VARCHAR` | 30 | 非空 (NOT NULL) / 无默认 | {'月结30天','月结60天','货到付款','预付定金'} | 采购商务条款属性 | CHECK(chk_supplier_settlement) |

#### 表 13：供应商供货品类（`supplier_category`）

- **数据结构名**：供应商供货品类（英文物理表名：`supplier_category`，对应 DFD 数据存储：D12）
- **含义说明**：将供应商多值属性“供货品类”按1NF拆分的原子关系表，记录供应商准入经营的商品大类。
- **组成**：｛供应商编号(`supplier_id`)，品类(`category`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **供应商编号** | `supplier_id` | 所属供应商编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 supplier.supplier_id | 复合主键第一列 | PK1 + FK -> supplier(supplier_id) |
| **品类** | `category` | 该供应商获批经营的单个商品大类 | `VARCHAR` | 40 | 非空 (NOT NULL) / 无默认 | 1~40个字符（如'乳品烘焙'） | 每行仅存一个原子品类，消除多值属性满足1NF | PK2 |

#### 表 14：资质（`supplier_qualification`）

- **数据结构名**：资质（英文物理表名：`supplier_qualification`，对应 DFD 数据存储：D12）
- **含义说明**：供应商持有的法定经营与冷链检疫证照记录，采购下单前须核验其审核结果与有效期。
- **组成**：｛资质编号(`qualification_id`)，供应商编号(`supplier_id`)，证件类型(`certificate_type`)，有效期至(`valid_until`)，审核结果(`review_result`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **资质编号** | `qualification_id` | 唯一标识一份供应商资质证照记录 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | 'QUAL001'~'QUAL99999' | 前缀QUAL加序号 | PK |
| **供应商编号** | `supplier_id` | 持证供应商编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 supplier.supplier_id | 一家供应商可持多份证照 | FK -> supplier(supplier_id)；索引 idx_qual_supplier_valid 首列 |
| **证件类型** | `certificate_type` | 法定证照或行业资质类别 | `VARCHAR` | 50 | 非空 (NOT NULL) / 无默认 | 如'营业执照','食品经营许可证','冷链运输资质','进口报关检疫证' | 1~50个字符 | 完全函数依赖于 qualification_id |
| **有效期至** | `valid_until` | 证照法定有效截止日期 | `DATE` | 3字节 (YYYY-MM-DD) | 非空 (NOT NULL) / 无默认 | 合法 DATE | 采购下单日须 <= valid_until 方视为资质有效 | 由 trg_po_bi_check 在创建采购单时动态比对 |
| **审核结果** | `review_result` | 商超品控对证照真伪与合规性的审查结论 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'待审核','审核通过','已驳回'} | 仅'审核通过'且未过期的证照可支撑采购下单 | CHECK(chk_qual_review) |

#### 表 15：供货协议（`supply_agreement`）

- **数据结构名**：供货协议（英文物理表名：`supply_agreement`，对应 DFD 数据存储：D12）
- **含义说明**：供应商与商品SKU之间的多对多签约关系表，将生效日纳入复合主键以保留续签历史并防有效期重叠。
- **组成**：｛供应商编号(`supplier_id`)，SKU(`sku_id`)，生效日(`effective_date`)，终止日(`termination_date`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **供应商编号** | `supplier_id` | 签约供应商编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 supplier.supplier_id | M:N联系表复合主键第1列 | PK1 + FK -> supplier(supplier_id) |
| **SKU** | `sku_id` | 签约供货的商品SKU编码 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 product_sku.sku_id | M:N联系表复合主键第2列 | PK2 + FK -> product_sku(sku_id) |
| **生效日** | `effective_date` | 本份供货协议正式生效日期 | `DATE` | 3字节 (YYYY-MM-DD) | 非空 (NOT NULL) / 无默认 | 合法 DATE | 纳入PK3以支持同一供应商对同一SKU历年续签留痕 | PK3；trg_supply_agree_bi/bu 校验同(供应商,SKU)区间不重叠 |
| **终止日** | `termination_date` | 本份供货协议到期终止日期 | `DATE` | 3字节 (YYYY-MM-DD) | 允许空 (NULL) / 无默认 | NULL 或 DATE >= effective_date | NULL表示长期有效；非空表示固定期限协议 | CHECK(termination_date IS NULL OR termination_date >= effective_date) |

### 3.1.3 采购与验收

#### 表 16：采购单（`purchase_order`）

- **数据结构名**：采购单（英文物理表名：`purchase_order`，对应 DFD 数据存储：D13）
- **含义说明**：采购员向已准入且资质有效供应商下达的补货订购单头，锁定目标收货库存地点。
- **组成**：｛采购单号(`po_no`)，供应商编号(`supplier_id`)，目标地点编号(`target_location_id`)，采购工号(`purchaser_id`)，下单时间(`ordered_at`)，单据状态(`po_status`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **采购单号** | `po_no` | 唯一标识一张采购订购单 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 'PO'+日期+序号（如 PO2026120101） | 预计每周约5张，年约260张 | PK；被采购明细、验收单、补货提醒引用 |
| **供应商编号** | `supplier_id` | 承接本采购单的供应商编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 supplier.supplier_id 且已准入 | 单张采购单面向单一供应商 | FK -> supplier(supplier_id)；trg_po_bi_check 校验准入与资质 |
| **目标地点编号** | `target_location_id` | 指定供应商送货的目标门店或云仓 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 inventory_location.location_id | 本期门店补货由供应商直送门店，云仓直送云仓 | FK -> inventory_location(location_id) |
| **采购工号** | `purchaser_id` | 创建并下达本采购单的采购员工号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 employee.employee_id（岗位='采购员'） | 采购责任追踪 | FK -> employee(employee_id)；trg_po_bi_check 校验岗位 |
| **下单时间** | `ordered_at` | 采购单正式下达时间戳 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 非空 (NOT NULL) / 无默认 | 合法 DATETIME | 用于核验下单当日供货协议与资质是否在有效期内 | 完全函数依赖于 po_no |
| **单据状态** | `po_status` | 采购单履约收货进度状态 | `VARCHAR` | 20 | 非空 (NOT NULL) / 默认 `已下单` | {'已下单','部分收货','已完成','已取消'} | 分批验收时由 sp_receive_goods 自动推进为'部分收货'或'已完成' | CHECK(chk_po_status) |

#### 表 17：采购明细（`purchase_order_item`）

- **数据结构名**：采购明细（英文物理表名：`purchase_order_item`，对应 DFD 数据存储：D13）
- **含义说明**：依附于采购单的弱实体，记录单内各行订购SKU与采购数量，设单列备选键po_item_id供实收明细简洁引用。
- **组成**：｛采购单号(`po_no`)，行号(`line_no`)，采购行标识(`po_item_id`)，SKU(`sku_id`)，采购数量(`order_qty`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **采购单号** | `po_no` | 所属采购单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 purchase_order.po_no | 弱实体父主键 | PK1 + FK -> purchase_order(po_no) |
| **行号** | `line_no` | 采购单内的明细顺序行号 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 正整数（1, 2, 3...） | 单内唯一部分键 | PK2 + CHECK(line_no > 0) |
| **采购行标识** | `po_item_id` | 全库唯一的采购明细单列代理备选键 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 自增(AUTO_INCREMENT) | BIGINT AUTO_INCREMENT (> 0) | 供实收明细单列外键引用，避免复制po_no破坏2NF（3.3节） | AK(UNIQUE NOT NULL)；被 goods_receipt_item.po_item_id 引用 |
| **SKU** | `sku_id` | 本行订购的商品SKU编码 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 product_sku.sku_id | 须在供货协议有效期内且温层兼容目标地点 | FK -> product_sku(sku_id)；trg_poi_bi_check 校验协议与温层 |
| **采购数量** | `order_qty` | 本行订购的商品总件数 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 正整数（> 0） | 分批验收累计合格实收量不得超过该值（C05） | CHECK(order_qty > 0)；派生已收量见视图 v_po_item_received |

#### 表 18：验收单（`goods_receipt`）

- **数据结构名**：验收单（英文物理表名：`goods_receipt`，对应 DFD 数据存储：D13）
- **含义说明**：供应商交货时的现场到货验收单头，支持同一张采购单分多批次到货产生多张验收单。
- **组成**：｛验收单号(`receipt_no`)，采购单号(`po_no`)，实收地点编号(`received_location_id`)，验收工号(`inspector_id`)，验收时间(`inspected_at`)，验收结果(`inspection_result`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **验收单号** | `receipt_no` | 唯一标识一次到货验收记录 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 'GR'+日期+序号（如 GR2026120101） | 预计每周约8张（一张采购单可对应多张验收单） | PK；被 goods_receipt_item.receipt_no 引用 |
| **采购单号** | `po_no` | 本次到货核销的目标采购单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 purchase_order.po_no | 采购单 1 : N 验收单 | FK -> purchase_order(po_no) |
| **实收地点编号** | `received_location_id` | 货物实际送达清点的库存地点编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 inventory_location.location_id | 按实记录以留存错送拒收证据；合格入库时须等于采购目标地点 | FK -> inventory_location(location_id)；trg_gri_bi_check 核对 |
| **验收工号** | `inspector_id` | 执行现场抽检清点的收货验收员工号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 employee.employee_id（岗位='收货验收员'） | 质量反向追溯关键责任人 | FK -> employee(employee_id) |
| **验收时间** | `inspected_at` | 完成现场抽检与登记的时间戳 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 非空 (NOT NULL) / 无默认 | 合法 DATETIME | 精确到秒 | 完全函数依赖于 receipt_no |
| **验收结果** | `inspection_result` | 本张验收单的整体结论汇总 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'全部合格','部分合格','全部拒收'} | 由各明细行合格/拒收分布决定 | CHECK(chk_gr_result) |

#### 表 19：实收明细（`goods_receipt_item`）

- **数据结构名**：实收明细（英文物理表名：`goods_receipt_item`，对应 DFD 数据存储：D13）
- **含义说明**：依附于验收单的弱实体，保留随货来货批号与现场实测存储条件快照，合格行关联建档批次入库，拒收行留存证据。
- **组成**：｛验收单号(`receipt_no`)，行号(`line_no`)，采购行标识(`po_item_id`)，来货批号(`supplier_lot_no`)，实收数量(`received_qty`)，实测存储条件(`measured_storage_condition`)，行验收结果(`line_result`)，建档批次号(`created_batch_no`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **验收单号** | `receipt_no` | 所属验收单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 goods_receipt.receipt_no | 弱实体父主键 | PK1 + FK -> goods_receipt(receipt_no) |
| **行号** | `line_no` | 验收单内的实收明细行号 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 正整数（1, 2, 3...） | 单内唯一部分键（同一次到货同一采购行若部分合格部分拒收可分2行记） | PK2 + CHECK(line_no > 0)；被 ledger_src_receipt 复合外键引用 |
| **采购行标识** | `po_item_id` | 核销对应的采购明细备选键 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 purchase_order_item.po_item_id | 必须隶属于本验收单头所指的同一张采购单 | FK -> purchase_order_item(po_item_id)；保护2NF不冗余po_no |
| **来货批号** | `supplier_lot_no` | 供应商随货同行单上印刷的原始批号快照 | `VARCHAR` | 40 | 非空 (NOT NULL) / 无默认 | 1~40个字符 | 无论合格或拒收均原样留存，供源头索赔核对 | 现场快照属性（3.4节） |
| **实收数量** | `received_qty` | 本行现场清点的实际来货件数 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 正整数（> 0） | 合格行计入已收数量并入库；拒收行仅留记录不入库 | CHECK(received_qty > 0)；C05 校验累计合格量 <= 采购数量 |
| **实测存储条件** | `measured_storage_condition` | 收货月台现场实测车厢/商品温层状况 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'常温','冷藏','冷冻','温控异常'} | 现场观察快照；若为'温控异常'或与SKU标准不符则必须拒收 | CHECK(chk_gri_measured_cond)；trg_gri_bi_check 强制校验 |
| **行验收结果** | `line_result` | 本行商品的抽检判定结论 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'合格','拒收'} | '合格'才建档入库；'拒收'不生成批次库存（R09） | CHECK(chk_gri_result_batch) 与 created_batch_no 严格联动 |
| **建档批次号** | `created_batch_no` | 验收合格后在系统内建档归入的商品批次号 | `VARCHAR` | 28 | 允许空 (NULL) / 无默认 | 合格时非空且存在于 product_batch；拒收时必为 NULL | 连接采购验收与商品批次库存的桥梁 | 可空 FK -> product_batch(batch_no) + CHECK 联动 |

#### 表 20：补货提醒（`replenishment_alert`）

- **数据结构名**：补货提醒（英文物理表名：`replenishment_alert`，对应 DFD 数据存储：D15）
- **含义说明**：当某地点某SKU可售量跌破补货阈值时生成的预警记录，固化触发瞬间的可售量快照与阈值快照。
- **组成**：｛提醒号(`alert_id`)，地点编号(`location_id`)，SKU(`sku_id`)，可售量快照(`available_snapshot`)，阈值快照(`threshold_snapshot`)，生成时间(`generated_at`)，提醒状态(`alert_status`)，采购单号(`po_no`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **提醒号** | `alert_id` | 唯一标识一条低库存补货预警记录 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 自增(AUTO_INCREMENT) | BIGINT AUTO_INCREMENT (> 0) | 系统按序自增生成 | PK |
| **地点编号** | `location_id` | 触发库存预警的门店或云仓编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 inventory_location.location_id | 按地点独立核算可售量与补货需求 | FK -> inventory_location(location_id) |
| **SKU** | `sku_id` | 触发低库存预警的商品SKU编码 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 product_sku.sku_id | 预警目标单品 | FK -> product_sku(sku_id) |
| **可售量快照** | `available_snapshot` | 生成提醒瞬间该地点该SKU的可售余额快照 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 整数且 < threshold_snapshot | 保留触发瞬间的历史证据（后续库存变化不改写此快照） | CHECK(available_snapshot < threshold_snapshot) |
| **阈值快照** | `threshold_snapshot` | 生成提醒瞬间商品主档设定的补货阈值快照 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 非负整数（>= 0） | 后续调高/调低SKU补货阈值不篡改历史提醒基准（3.3节） | CHECK(threshold_snapshot >= 0) |
| **生成时间** | `generated_at` | 系统扫描生成本条提醒的时间戳 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 非空 (NOT NULL) / 无默认 | 合法 DATETIME | 精确到秒 | 完全函数依赖于 alert_id |
| **提醒状态** | `alert_status` | 补货提醒的处理生命周期状态 | `VARCHAR` | 20 | 非空 (NOT NULL) / 默认 `待处理` | {'待处理','已转采购','已解除','已忽略'} | R08：生成时为'待处理'，采购员确认下单后转'已转采购'，收货补足后自动'已解除' | CHECK(chk_alert_status) |
| **采购单号** | `po_no` | 采购员确认响应本提醒所下达的采购单号 | `VARCHAR` | 24 | 允许空 (NULL) / 无默认 | NULL 或存在于 purchase_order.po_no | 未下单前为NULL；多条同供应商提醒可合并指向同一张采购单（0..N:0..1） | 可空 FK -> purchase_order(po_no) |

### 3.1.4 销售与履约

#### 表 21：非会员购买人（`guest_buyer`）

- **数据结构名**：非会员购买人（英文物理表名：`guest_buyer`，对应 DFD 数据存储：D8）
- **含义说明**：课程原型设定下通过App按非会员价线上下单的非会员顾客档案，与会员体系物理隔离。
- **组成**：｛购买人编号(`buyer_id`)，姓名(`buyer_name`)，手机号(`phone`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **购买人编号** | `buyer_id` | 唯一标识一名线上非会员购买人 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 'G00001'~'G999999' | 前缀G加序号（课程原型设定支持非会员线上下单） | PK；被 sales_order.buyer_id 引用 |
| **姓名** | `buyer_name` | 非会员收货/下单联系人姓名 | `VARCHAR` | 40 | 非空 (NOT NULL) / 无默认 | 1~40个字符 | 顾客姓名 | 完全函数依赖于 buyer_id |
| **手机号** | `phone` | 非会员联系电话 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | 1~20个字符 | 用于配送联系及问题批次正向召回通知 | 完全函数依赖于 buyer_id |

#### 表 22：配送区域（`delivery_zone`）

- **数据结构名**：配送区域（英文物理表名：`delivery_zone`，对应 DFD 数据存储：D4）
- **含义说明**：同城即时配送划分的地理网格片区，用于校验线上收货地址是否超区及匹配候选履约云仓。
- **组成**：｛区域编号(`zone_id`)，城市(`city`)，范围描述(`zone_description`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **区域编号** | `zone_id` | 唯一标识一个同城即时配送电子围栏片区 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 'Z001'~'Z999' | 前缀Z加3位区域号 | PK；被 warehouse_coverage.zone_id 与 sales_order.zone_id 引用 |
| **城市** | `city` | 配送区域所属城市名称 | `VARCHAR` | 40 | 非空 (NOT NULL) / 无默认 | 1~40个字符（原型限定为'杭州市'） | 体现“同一城市、一店两仓”范围限定 | 完全函数依赖于 zone_id |
| **范围描述** | `zone_description` | 该配送区域覆盖的行政街道与商圈边界说明 | `VARCHAR` | 200 | 非空 (NOT NULL) / 无默认 | 1~200个字符 | 供地址匹配校验（F09）展示 | 完全函数依赖于 zone_id |

#### 表 23：云仓覆盖（`warehouse_coverage`）

- **数据结构名**：云仓覆盖（英文物理表名：`warehouse_coverage`，对应 DFD 数据存储：D4）
- **含义说明**：云仓与配送区域的多对多联系表，外键严格指向云仓子表，界定各云仓可承接的极速达空间范围。
- **组成**：｛云仓编号(`warehouse_id`)，区域编号(`zone_id`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **云仓编号** | `warehouse_id` | 提供配送覆盖的云仓地点编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 cloud_warehouse.location_id | 仅允许云仓参与配送覆盖，门店不参与即时配送 | PK1 + FK -> cloud_warehouse(location_id)（ISA子类精确外键） |
| **区域编号** | `zone_id` | 被该云仓覆盖的配送区域编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 delivery_zone.zone_id | 一个区域可由1~2个云仓覆盖，亦可无云仓覆盖（超区） | PK2 + FK -> delivery_zone(zone_id) |

#### 表 24：销售订单（`sales_order`）

- **数据结构名**：销售订单（英文物理表名：`sales_order`，对应 DFD 数据存储：D8）
- **含义说明**：统一承载线下门店结账与线上云仓下单的交易主单据，遵循C08身份XOR约束与“存地址/运费快照、算渠道/实收派生”原则。
- **组成**：｛订单号(`order_no`)，卡号(`card_no`)，购买人编号(`buyer_id`)，履约地点编号(`fulfill_location_id`)，区域编号(`zone_id`)，收银工号(`cashier_id`)，下单时间(`ordered_at`)，运费(`shipping_fee`)，收货地址快照(`address_snapshot`)，订单状态(`order_status`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **订单号** | `order_no` | 唯一标识一笔线下门店或线上App销售订单 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 'SO'+日期+序号（如 SO202612050002） | 门店约20单/日、线上约300单/日，年约11.7万单 | PK；被订单明细、支付记录、配送单、退货单、销售记账来源引用 |
| **卡号** | `card_no` | 会员订单实际出示或绑定的会员卡号 | `VARCHAR` | 20 | 允许空 (NULL) / 无默认 | NULL 或存在于 member_card.card_no | 非空表示为会员订单并适用会员价；门店订单必填 | 可空 FK -> member_card(card_no)；与 buyer_id 满足 C08 XOR 互斥 |
| **购买人编号** | `buyer_id` | 线上非会员订单关联的购买人编号 | `VARCHAR` | 16 | 允许空 (NULL) / 无默认 | NULL 或存在于 guest_buyer.buyer_id | 非空表示为非会员线上订单并适用非会员价；门店订单必为NULL | 可空 FK -> guest_buyer(buyer_id)；CHECK(chk_so_customer_xor, chk_so_guest_online_only) |
| **履约地点编号** | `fulfill_location_id` | 整单唯一锁定的出货门店或履约云仓编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 inventory_location.location_id | 位于store子表推导为线下订单，位于cloud_warehouse子表推导为线上订单（不支持跨仓拆单） | FK -> inventory_location(location_id)；决定派生列 order_channel |
| **区域编号** | `zone_id` | 线上订单收货地址匹配的配送区域编号 | `VARCHAR` | 16 | 允许空 (NULL) / 无默认 | 线上单非空且(fulfill_location_id, zone_id)在云仓覆盖表中；门店单必为NULL | 用于核验选仓覆盖合法性（R05） | 可空 FK -> delivery_zone(zone_id) + CHECK(chk_so_channel_fields) |
| **收银工号** | `cashier_id` | 线下门店结账经办的收银员工号 | `VARCHAR` | 16 | 允许空 (NULL) / 无默认 | 门店单非空（岗位='门店收银员'）；线上单必为NULL | 线下收银责任追踪 | 可空 FK -> employee(employee_id) + CHECK(chk_so_channel_fields) |
| **下单时间** | `ordered_at` | 门店结账完成或线上提交订单的时间戳 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 非空 (NOT NULL) / 无默认 | 合法 DATETIME | 用于验卡有效期判定及售后30天退货时限起算（R10） | 索引 idx_order_card_time / idx_order_loc_time_status 关键列 |
| **运费** | `shipping_fee` | 本单应收即时配送运费金额 | `DECIMAL` | 10,2 | 非空 (NOT NULL) / 默认 `0.00` | DECIMAL(10,2) >= 0（门店为0；线上会员满99免运否则15，非会员15） | 单位：元 | CHECK(shipping_fee >= 0)；与明细金额之和构成订单应付总额 |
| **收货地址快照** | `address_snapshot` | 线上下单瞬间固化的详细收货地址文本 | `VARCHAR` | 255 | 允许空 (NULL) / 无默认 | 线上单非空（1~255字符）；门店单必为NULL | 顾客事后修改个人地址簿不影响历史订单履约与追溯快照 | CHECK(chk_so_channel_fields) |
| **订单状态** | `order_status` | 订单当前所处的履约与售后生命周期状态 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'待支付','已支付','已出库','已完成','已取消','退货中','已退货'} | 严格受 trg_sales_order_bu 状态机保护（C07/R07） | CHECK(chk_so_status) + 状态迁移触发器 |

#### 表 25：订单明细（`sales_order_item`）

- **数据结构名**：订单明细（英文物理表名：`sales_order_item`，对应 DFD 数据存储：D8）
- **含义说明**：依附于销售订单的弱实体，持久化交易瞬间的成交单价快照（deal_price），不冗余存储已退数量与已退金额。
- **组成**：｛订单号(`order_no`)，行号(`line_no`)，SKU(`sku_id`)，数量(`quantity`)，成交单价(`deal_price`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **订单号** | `order_no` | 所属销售订单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 sales_order.order_no | 弱实体父主键（平均每单约4行，年约46.7万行） | PK1 + FK -> sales_order(order_no) |
| **行号** | `line_no` | 订单内的商品明细行号 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 正整数（1, 2, 3...） | 单内唯一部分键 | PK2 + CHECK(line_no > 0)；被库存预占与实际销售批次复合外键引用 |
| **SKU** | `sku_id` | 购买的商品SKU编码 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 product_sku.sku_id | 线上单须可线上销售，非会员不可购仅会员专享品 | FK -> product_sku(sku_id)；trg_soi_bi_check 校验渠道/身份/温层 |
| **数量** | `quantity` | 本明细行购买的商品件数 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 正整数（> 0） | 结账或出库完成时须等于该行各实际销售批次 sold_qty 之和（C02） | CHECK(quantity > 0) |
| **成交单价** | `deal_price` | 下单瞬间锁定的单件实际成交价格快照 | `DECIMAL` | 10,2 | 非空 (NOT NULL) / 无默认 | DECIMAL(10,2) >= 0 | 会员单取下单时member_price，非会员取non_member_price；后续SKU调价不改写历史成交额 | 历史交易快照（3.3/3.4节），CHECK(deal_price >= 0) |

#### 表 26：支付记录（`payment_record`）

- **数据结构名**：支付记录（英文物理表名：`payment_record`，对应 DFD 数据存储：D9）
- **含义说明**：销售订单的收款流水凭证，支持订单实收金额实时汇总以及后续售后退货按原支付流水原路退回。
- **组成**：｛支付流水号(`payment_txn_no`)，订单号(`order_no`)，支付方式(`payment_method`)，金额(`amount`)，支付时间(`paid_at`)，支付状态(`payment_status`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **支付流水号** | `payment_txn_no` | 唯一标识一笔订单收款支付记录 | `VARCHAR` | 28 | 非空 (NOT NULL) / 无默认 | 'PAY'+日期+序号（如 PAY202612050002） | 收款渠道交易凭证号 | PK；被 refund_record.payment_txn_no 引用以执行原路退回 |
| **订单号** | `order_no` | 关联付款的销售订单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 sales_order.order_no | 一笔订单可有多条尝试记录，成功支付汇总为订单实收金额 | FK -> sales_order(order_no)；覆盖索引 idx_pay_order_status_amt |
| **支付方式** | `payment_method` | 顾客使用的支付工具渠道 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'微信支付','支付宝','银联云闪付','银行卡','现金'} | 退款时按该原支付渠道原路退回 | CHECK(chk_pay_method) |
| **金额** | `amount` | 本笔支付流水交易金额 | `DECIMAL` | 10,2 | 非空 (NOT NULL) / 无默认 | DECIMAL(10,2) > 0 | 单位：元；该笔流水下累计退款不得超过此金额（3.5节） | CHECK(amount > 0) |
| **支付时间** | `paid_at` | 支付结果的确认时间 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 非空 (NOT NULL) / 无默认 | 合法 DATETIME | 成功或失败尝试的确认时间，精确到秒 | 完全函数依赖于 payment_txn_no |
| **支付状态** | `payment_status` | 本笔支付交易的结算状态 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'待支付','支付成功','支付失败','已撤销'} | 仅'支付成功'计入订单实收；出库前取消已付订单置为'已撤销' | CHECK(chk_pay_status)；已入账禁止物理删除 |

#### 表 27：配送单（`delivery_order`）

- **数据结构名**：配送单（英文物理表名：`delivery_order`，对应 DFD 数据存储：D11）
- **含义说明**：线上订单拣货出库后交接给即时配送骑手的履约单据，以订单号为非空唯一备选键实现与销售订单1:0..1关联。
- **组成**：｛配送单号(`delivery_no`)，订单号(`order_no`)，配送商(`carrier`)，配送员(`courier_name`)，配送状态(`delivery_status`)，送达时间(`delivered_at`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **配送单号** | `delivery_no` | 唯一标识一张即时配送履约运单 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 'DL'+日期+序号（如 DL202612050002） | 云仓拣货出库时同步生成 | PK |
| **订单号** | `order_no` | 关联履约的线上销售订单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 sales_order.order_no 且履约地点为云仓 | 非空唯一备选键，实现销售订单与配送单 1:0..1 关联 | AK(UNIQUE NOT NULL) + FK -> sales_order(order_no)；trg_delivery_bi_check 拦截门店单 |
| **配送商** | `carrier` | 承接本单同城配送的运力平台名称 | `VARCHAR` | 40 | 非空 (NOT NULL) / 无默认 | 如'山姆极速达专送','达达快送','顺丰同城'（1~40字符） | 即时配送合作方 | 完全函数依赖于 delivery_no |
| **配送员** | `courier_name` | 实际接单骑手姓名与工号标识 | `VARCHAR` | 40 | 非空 (NOT NULL) / 无默认 | 1~40个字符（如'骑手陈飞(D101)'） | 对应第1章表1-1主体B4配送员交接记录 | 完全函数依赖于 delivery_no |
| **配送状态** | `delivery_status` | 运单在途交接进度状态 | `VARCHAR` | 20 | 非空 (NOT NULL) / 默认 `待取货` | {'待取货','配送中','已送达','配送异常'} | 送达确认后推进为'已送达'并同步将销售订单置为'已完成' | CHECK(chk_delivery_status) |
| **送达时间** | `delivered_at` | 骑手确认签收送达的实际时间戳 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 允许空 (NULL) / 无默认 | 未送达时必为 NULL；'已送达'时非空 DATETIME | 业务事实未发生前允许为空（3.2节） | CHECK(chk_delivery_time) 严格绑定状态与时间非空性 |

#### 表 28：库存预占（`stock_reservation`）

- **数据结构名**：库存预占（英文物理表名：`stock_reservation`，对应 DFD 数据存储：D6）
- **含义说明**：依附于线上订单明细与批次库存的弱实体，管控“下单预占、取消释放、出库转已扣减”三态生命周期。
- **组成**：｛订单号(`order_no`)，行号(`line_no`)，库存项号(`stock_item_id`)，预占数量(`reserved_qty`)，预占状态(`reservation_status`)，预占时间(`reserved_at`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **订单号** | `order_no` | 发起库存锁定的线上销售订单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 sales_order_item.order_no | 复合主键第1列、复合外键第1列 | PK1 + FK1 -> sales_order_item(order_no, line_no) |
| **行号** | `line_no` | 发起库存锁定的线上订单明细行号 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 sales_order_item.line_no | 复合主键第2列、复合外键第2列 | PK2 + FK2 -> sales_order_item(order_no, line_no) |
| **库存项号** | `stock_item_id` | 被预占锁定的具体云仓批次库存项标识 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 batch_inventory.stock_item_id | 地点须等于订单履约云仓、批次SKU须等于订单行SKU | PK3 + FK -> batch_inventory(stock_item_id)；覆盖索引 idx_res_item_status_qty |
| **预占数量** | `reserved_qty` | 本订单行在该批次库存项上锁定的件数 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 正整数（> 0） | 同一库存项全部'有效'预占之和 <= 实物在库量（C01） | CHECK(reserved_qty > 0)；trg_res_bi_check 校验不超在库量 |
| **预占状态** | `reservation_status` | 预占生命周期三态标志 | `VARCHAR` | 20 | 非空 (NOT NULL) / 默认 `有效` | {'有效','已释放','已扣减'} | '有效'占用可售余额；取消转'已释放'；拣货出库转'已扣减'（R06） | CHECK(chk_res_status)；trg_res_bu_check 禁止逆向复活 |
| **预占时间** | `reserved_at` | 下单锁定批次库存的时间戳 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 非空 (NOT NULL) / 无默认 | 合法 DATETIME | 精确到秒 | 完全函数依赖于 (order_no, line_no, stock_item_id) |

#### 表 29：实际销售批次（`sales_batch_allocation`）

- **数据结构名**：实际销售批次（英文物理表名：`sales_batch_allocation`，对应 DFD 数据存储：D10）
- **含义说明**：记录每条订单明细实际从哪些库存项（地点+批次）出货及对应数量，支持多批次凑单与售后精确按批次退货追溯。
- **组成**：｛订单号(`order_no`)，行号(`line_no`)，库存项号(`stock_item_id`)，销售分摊号(`allocation_id`)，售出数量(`sold_qty`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **订单号** | `order_no` | 实际出货对应的销售订单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 sales_order_item.order_no | 复合主键第1列 | PK1 + FK1 -> sales_order_item(order_no, line_no) |
| **行号** | `line_no` | 实际出货对应的订单明细行号 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 sales_order_item.line_no | 复合主键第2列（一行可对应多个批次凑单出货） | PK2 + FK2 -> sales_order_item(order_no, line_no) |
| **库存项号** | `stock_item_id` | 实际扣减出货的门店/云仓批次库存项标识 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 batch_inventory.stock_item_id | 复合主键第3列，正向质量追溯的核心连接键 | PK3 + FK -> batch_inventory(stock_item_id)；索引 idx_sba_item_order |
| **销售分摊号** | `allocation_id` | 全库唯一的实际销售批次单列代理备选键 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 自增(AUTO_INCREMENT) | BIGINT AUTO_INCREMENT (> 0) | 供退货明细单列外键简洁引用，避免复制三列复合键并保护2NF（3.1/3.3节） | AK(UNIQUE NOT NULL)；被 return_item.allocation_id 引用 |
| **售出数量** | `sold_qty` | 从该批次库存项实际售出交付的商品件数 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 正整数（> 0） | 同一(order_no, line_no)下各分摊行 sold_qty 之和严格等于订单明细 quantity（C02） | CHECK(sold_qty > 0)；派生登记来源见 v_sales_batch_source |

### 3.1.5 退货与退款

#### 表 30：退货单（`return_order`）

- **数据结构名**：退货单（英文物理表名：`return_order`，对应 DFD 数据存储：D14）
- **含义说明**：凭原销售订单发起的线上/线下售后退货主单，统一记录退货原因、审核或现场查验结论、驳回说明与签收时间。
- **组成**：｛退货单号(`return_no`)，原订单号(`order_no`)，接收地点编号(`receive_location_id`)，查验工号(`inspector_id`)，申请时间(`applied_at`)，原因(`reason`)，审核或查验结果(`review_result`)，驳回原因(`reject_reason`)，签收时间(`signed_at`)，退货状态(`return_status`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **退货单号** | `return_no` | 唯一标识一张线上或线下退货申请单 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 'RO'+日期+序号（如 RO202612060001） | 预计约5单/日，年约1,825单 | PK；被 return_item.return_no 与 refund_record.return_no 引用 |
| **原订单号** | `order_no` | 本次退货所依据的原销售订单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 sales_order.order_no | 退货必须凭原订单（R10），退货渠道按原销售订单还原 | FK -> sales_order(order_no)；索引 idx_ro_order_status |
| **接收地点编号** | `receive_location_id` | 实际接收退回商品的门店或云仓编号 | `VARCHAR` | 16 | 允许空 (NULL) / 无默认 | 申请时可为 NULL；签收/现场查验时填入 inventory_location.location_id | 支持线上订单退回云仓或就近送回线下门店（表1-3） | 可空 FK -> inventory_location(location_id) |
| **查验工号** | `inspector_id` | 执行线上审核/质检或门店现场查验的员工工号 | `VARCHAR` | 16 | 允许空 (NULL) / 无默认 | 待处理时为 NULL；处理后填入 employee.employee_id | 留存审核查验经办责任人（3.5节） | 可空 FK -> employee(employee_id) |
| **申请时间** | `applied_at` | 顾客提交退货申请的时间戳 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 非空 (NOT NULL) / 无默认 | 合法 DATETIME 且距原单 ordered_at 不超过30天 | sp_apply_return 校验 DATEDIFF <= 30（R10） | 完全函数依赖于 return_no |
| **原因** | `reason` | 顾客申报的退货原因说明 | `VARCHAR` | 200 | 非空 (NOT NULL) / 无默认 | 1~200个字符 | 如口感异常质量问题、未拆封七天无理由等 | 完全函数依赖于 return_no |
| **审核或查验结果** | `review_result` | 线上售后审核或线下现场查验的判定结论 | `VARCHAR` | 20 | 允许空 (NULL) / 无默认 | NULL 或 {'通过','驳回'} | 待审核/待查验时为NULL；驳回时不进入退款流程（R11） | CHECK(chk_ro_review_result) |
| **驳回原因** | `reject_reason` | 审核或现场查验不通过时的具体拒绝说明 | `VARCHAR` | 200 | 允许空 (NULL) / 无默认 | review_result='驳回'时非空（1~200字符）；其余可为NULL | 落实规则R11“审核不通过要说明原因” | CHECK(chk_ro_reject_reason) 强制驳回必填原因 |
| **签收时间** | `signed_at` | 门店或云仓收到退回实物并完成交接的时间戳 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 允许空 (NULL) / 无默认 | 未签收或驳回时为 NULL；签收/现场查验后非空 DATETIME | 退回商品必须签收质检后方可退款（1.4.4节） | 完全函数依赖于 return_no |
| **退货状态** | `return_status` | 退货单全流程处理进度状态 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'待审核','待查验','已驳回','待寄回','已签收待质检','待退款','已结算'} | 全额退款与实物处置完毕后置为'已结算'，此时才计入订单行已退数量（3.5节） | CHECK(chk_ro_status) |

#### 表 31：退货明细（`return_item`）

- **数据结构名**：退货明细（英文物理表名：`return_item`，对应 DFD 数据存储：D14）
- **含义说明**：依附于退货单的弱实体，通过销售分摊号直连原售出批次，记录申请数量、核准数量、质检结果与实物处置方式。
- **组成**：｛退货单号(`return_no`)，退货行号(`return_line_no`)，退货行标识(`return_item_id`)，销售分摊号(`allocation_id`)，申请数量(`requested_qty`)，核准数量(`approved_qty`)，质检结果(`qc_result`)，处置方式(`disposal_method`)，处置时间(`disposed_at`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **退货单号** | `return_no` | 所属退货单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 return_order.return_no | 弱实体父主键 | PK1 + FK -> return_order(return_no) |
| **退货行号** | `return_line_no` | 退货单内的明细行号 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 正整数（1, 2, 3...） | 单内唯一部分键 | PK2 + CHECK(return_line_no > 0) |
| **退货行标识** | `return_item_id` | 全库唯一的退货明细单列代理备选键 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 自增(AUTO_INCREMENT) | BIGINT AUTO_INCREMENT (> 0) | 统一供退款分摊与退货记账来源单列外键引用（已锁定设计口径2） | AK(UNIQUE NOT NULL)；被 refund_allocation 与 ledger_src_return 引用 |
| **销售分摊号** | `allocation_id` | 精确追溯至原实际销售批次记录的备选键 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 sales_batch_allocation.allocation_id | 必须隶属于本退货单头的原销售订单，支撑跨批次退货精确回库/报损 | FK -> sales_batch_allocation(allocation_id)；trg_ri_bi_check 校验同源订单与防超退 |
| **申请数量** | `requested_qty` | 顾客申请退回的商品件数 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 正整数（1 <= requested_qty <= 剩余可退量） | 并发申请时合并计入未完结申请防超退 | CHECK(requested_qty > 0) |
| **核准数量** | `approved_qty` | 签收质检或现场查验后核准可退的件数 | `INT` | 4字节 (32位有符号整数) | 允许空 (NULL) / 无默认 | 待质检时为 NULL；质检后 0 <= approved_qty <= requested_qty | 同一销售分摊累计核准量 <= 原售出量（C03） | CHECK(chk_ri_qty) + trg_ri_bu_check 跨行累计限额 |
| **质检结果** | `qc_result` | 退回商品实物的质量查验定级 | `VARCHAR` | 20 | 允许空 (NULL) / 无默认 | NULL 或 {'完好可售','包装破损','质量问题','临期变质'} | 决定实物能否二次销售上架（R13） | CHECK(chk_ri_qc_result) |
| **处置方式** | `disposal_method` | 退回商品的库存去向处置指令 | `VARCHAR` | 20 | 允许空 (NULL) / 无默认 | NULL 或 {'重新入库','门店上架','报损销毁'} | 完好可售方可重新入库/门店上架；其余一律报损销毁严禁回可售库（R13） | CHECK(chk_ri_disposal, chk_ri_qc_disposal_match) |
| **处置时间** | `disposed_at` | 完成退货入库或报损流水记账的时间戳 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 允许空 (NULL) / 无默认 | 未处置前为 NULL；处置后为 DATETIME | 精确到秒 | 由 sp_refund_return 写入流水后同步回填 |

#### 表 32：退款记录（`refund_record`）

- **数据结构名**：退款记录（英文物理表名：`refund_record`，对应 DFD 数据存储：D9）
- **含义说明**：售后专员审核质检完成后向原支付流水发起的原路退款资金凭证，受多重累计退款上限约束。
- **组成**：｛退款单号(`refund_no`)，退货单号(`return_no`)，原支付流水号(`payment_txn_no`)，退款工号(`refund_operator_id`)，金额(`amount`)，退款时间(`refunded_at`)，退款状态(`refund_status`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **退款单号** | `refund_no` | 唯一标识一笔售后退款资金流水 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 'RF'+日期+序号（如 RF202612060001） | 支持一张退货单一次或分次退款 | PK；被 refund_allocation.refund_no 引用 |
| **退货单号** | `return_no` | 本次退款结算对应的退货单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 return_order.return_no（状态须达待退款） | 关联售后审批依据 | FK -> return_order(return_no) |
| **原支付流水号** | `payment_txn_no` | 原路退回所指向的原销售订单支付流水号 | `VARCHAR` | 28 | 非空 (NOT NULL) / 无默认 | 存在于 payment_record.payment_txn_no 且属同一原订单 | 保证原路退回且同笔支付累计退款 <= 原支付额（R14/3.5） | FK -> payment_record(payment_txn_no)；trg_rf_bi_check 校验同单与限额 |
| **退款工号** | `refund_operator_id` | 执行退款审批划款的售后专员工号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 employee.employee_id（岗位必为'售后专员'） | 落实“退款仅对售后岗位开放”的岗位内控铁律 | FK -> employee(employee_id)；trg_rf_bi_check + 数据库角色双重管控 |
| **金额** | `amount` | 本笔退款单实际退还顾客的金额 | `DECIMAL` | 10,2 | 非空 (NOT NULL) / 无默认 | DECIMAL(10,2) > 0 | 须等于本退款单在 refund_allocation 中各分摊行金额之和 | CHECK(amount > 0)；C04 校验订单累计退款 <= 订单实付 |
| **退款时间** | `refunded_at` | 退款执行完成时间戳 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 非空 (NOT NULL) / 无默认 | 合法 DATETIME | 精确到秒 | 审计防删触发器 trg_rf_bd_forbid 保护 |
| **退款状态** | `refund_status` | 退款渠道处理状态 | `VARCHAR` | 20 | 非空 (NOT NULL) / 默认 `退款成功` | {'处理中','退款成功','退款失败'} | 仅'退款成功'计入退货单已退总额与订单行已退金额 | CHECK(chk_rf_status) |

#### 表 33：退款分摊（`refund_allocation`）

- **数据结构名**：退款分摊（英文物理表名：`refund_allocation`，对应 DFD 数据存储：D9/D14）
- **含义说明**：精细化财务对账表，记录每笔退款记录分摊到各条退货明细行的具体金额，支撑订单行已退金额无膨胀聚合。
- **组成**：｛退款单号(`refund_no`)，退货行标识(`return_item_id`)，分摊金额(`allocated_amount`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **退款单号** | `refund_no` | 所属退款记录单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 refund_record.refund_no | 复合主键第1列 | PK1 + FK -> refund_record(refund_no) |
| **退货行标识** | `return_item_id` | 被分摊退款的退货明细行备选键 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 return_item.return_item_id 且隶属同一退货单 | 复合主键第2列 | PK2 + FK -> return_item(return_item_id) |
| **分摊金额** | `allocated_amount` | 本笔退款分摊到该退货明细行的具体金额 | `DECIMAL` | 10,2 | 非空 (NOT NULL) / 无默认 | DECIMAL(10,2) > 0 | 退货行累计分摊 <= 核准量×成交单价；原订单行累计分摊 <= 行成交额（C03） | CHECK(allocated_amount > 0)；trg_ra_bi_check 四重限额核验 |

### 3.1.6 库存与溯源

#### 表 34：批次库存（`batch_inventory`）

- **数据结构名**：批次库存（英文物理表名：`batch_inventory`，对应 DFD 数据存储：D6）
- **含义说明**：按（库存地点，商品批次）双维粒度设立的实物库存台账（弱实体），仅持久化实物在库量，设单列备选键stock_item_id。
- **组成**：｛地点编号(`location_id`)，批次号(`batch_no`)，库存项号(`stock_item_id`)，在库量(`on_hand_qty`)，批次状态(`batch_status`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **地点编号** | `location_id` | 持有该批次商品的门店或云仓编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 inventory_location.location_id | 同一批次在门店与两云仓各自独立建账（预计约3,000行） | PK1 + FK -> inventory_location(location_id) |
| **批次号** | `batch_no` | 库存商品对应的商品批次号 | `VARCHAR` | 28 | 非空 (NOT NULL) / 无默认 | 存在于 product_batch.batch_no | 不冗余存放SKU编码以消除 batch_no->sku_id 部分依赖（3.3节） | PK2 + FK -> product_batch(batch_no) |
| **库存项号** | `stock_item_id` | 全库唯一的（地点×批次）库存项单列代理备选键 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 自增(AUTO_INCREMENT) | BIGINT AUTO_INCREMENT (> 0) | 供库存预占、实际销售批次、库存流水简洁引用 | AK(UNIQUE NOT NULL)；被 stock_reservation、sales_batch_allocation、stock_ledger 引用 |
| **在库量** | `on_hand_qty` | 当前地点该批次实际持有的实物库存件数 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 默认 `0` | 非负整数（>= 0，且 >= 当前有效预占总量） | 仅持久化实物量，由库存流水触发器 trg_ledger_ai_sync_stock 统一维护 | CHECK(on_hand_qty >= 0) + trg_bi_bu_check；可售余额见 v_batch_inventory_available |
| **批次状态** | `batch_status` | 该地点该批次的库存质量与效期管控状态 | `VARCHAR` | 20 | 非空 (NOT NULL) / 默认 `正常可售` | {'正常可售','临期预警','质量冻结','已过期'} | '质量冻结'或'已过期'批次立即从线上选仓与可售量中剔除 | CHECK(chk_bi_status)；允许库存管理员列级 UPDATE |

#### 表 35：库存调整单（`stock_adjustment`）

- **数据结构名**：库存调整单（英文物理表名：`stock_adjustment`，对应 DFD 数据存储：D6/D7）
- **含义说明**：库存管理员执行周期盘点（盘盈/盘亏）或日常巡检报损的正式审批业务凭证。
- **组成**：｛调整单号(`adjustment_no`)，地点编号(`location_id`)，执行工号(`operator_id`)，调整类型(`adjustment_type`)，调整原因(`adjustment_reason`)，调整时间(`adjusted_at`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **调整单号** | `adjustment_no` | 唯一标识一张盘点盈亏或日常报损单据 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 'ADJ'+日期+序号（如 ADJ2026120601） | 修正门店/云仓账实差异（R02）或破损下架的正式依据 | PK；被 ledger_src_adjustment.adjustment_no 引用 |
| **地点编号** | `location_id` | 发生盘点调整或报损的库存地点编号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 inventory_location.location_id | 调整流水涉及的库存项必须归属该同一地点 | FK -> inventory_location(location_id) |
| **执行工号** | `operator_id` | 发起盘点与报损的库存管理员工号 | `VARCHAR` | 16 | 非空 (NOT NULL) / 无默认 | 存在于 employee.employee_id（岗位='库存管理员'） | 盘损责任追踪 | FK -> employee(employee_id) |
| **调整类型** | `adjustment_type` | 库存调整业务性质分类 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'盘点盘盈','盘点盘亏','日常报损'} | 盘盈增加实物在库量，盘亏与报损扣减实物在库量 | CHECK(chk_adj_type) |
| **调整原因** | `adjustment_reason` | 盘点差异成因或实物破损报损说明 | `VARCHAR` | 200 | 非空 (NOT NULL) / 无默认 | 1~200个字符 | 审计备查说明 | 完全函数依赖于 adjustment_no |
| **调整时间** | `adjusted_at` | 盘点或报损执行入账时间戳 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 非空 (NOT NULL) / 无默认 | 合法 DATETIME | 精确到秒 | 完全函数依赖于 adjustment_no |

#### 表 36：库存流水（`stock_ledger`）

- **数据结构名**：库存流水（英文物理表名：`stock_ledger`，对应 DFD 数据存储：D7）
- **含义说明**：驱动实物在库量增减的不可篡改原子流水账（预计1,000条/日），不设稀疏可空外键，由4张溯源子表承接来源。
- **组成**：｛流水号(`ledger_id`)，库存项号(`stock_item_id`)，变动类型(`change_type`)，变动数量(`change_qty`)，发生时间(`occurred_at`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **流水号** | `ledger_id` | 唯一标识一条实物库存增减变动原子流水 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 自增(AUTO_INCREMENT) | BIGINT AUTO_INCREMENT (> 0) | 全库最高频增长表（约1,000条/日，年约36.5万条），用8字节BIGINT防溢出 | PK；在4张记账来源子表中合计出现恰1次（互斥且全覆盖） |
| **库存项号** | `stock_item_id` | 发生实物数量变动的（地点×批次）库存项号 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 batch_inventory.stock_item_id | 插入流水后触发器自动同步更新该库存项 on_hand_qty | FK -> batch_inventory(stock_item_id)；索引 idx_ledger_item_time |
| **变动类型** | `change_type` | 导致实物库存增减的7类标准业务动作 | `VARCHAR` | 20 | 非空 (NOT NULL) / 无默认 | {'收货入库','销售出库','退货入库','退货报损','盘盈','盘亏','报损'} | 预占与释放不改动实物在库量故不写此表；不可售退货写+退货入库与-退货报损双流水 | CHECK(chk_ledger_type_sign) 严格绑定变动类型与正负号 |
| **变动数量** | `change_qty` | 本次实物库存增减的有符号件数 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 入库/盘盈 > 0；出库/退货报损/盘亏/报损 < 0（非0整数） | 某库存项全部历史流水 change_qty 累加和恒等于当前 on_hand_qty | CHECK(chk_ledger_type_sign)；v_audit_on_hand 实时审计对账 |
| **发生时间** | `occurred_at` | 库存变动记账时间戳 | `DATETIME` | 5字节 (YYYY-MM-DD HH:MM:SS) | 非空 (NOT NULL) / 无默认 | 合法 DATETIME | 精确到秒 | trg_ledger_bd_forbid 严禁物理删除历史流水 |

#### 表 37：销售记账来源（`ledger_src_sale`）

- **数据结构名**：销售记账来源（英文物理表名：`ledger_src_sale`，对应 DFD 数据存储：D7）
- **含义说明**：库存流水四路溯源子表之一，将“销售出库”流水1:1绑定至来源销售订单。
- **组成**：｛流水号(`ledger_id`)，订单号(`order_no`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **流水号** | `ledger_id` | 关联的销售出库库存流水号 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 stock_ledger.ledger_id（change_type='销售出库'） | 1:1绑定库存流水，且与其他3张来源表互斥 | PK + FK -> stock_ledger(ledger_id)；trg_lss_bi_mutex 校验四选一互斥 |
| **订单号** | `order_no` | 触发该笔出库流水的销售订单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 sales_order.order_no（履约地点须等于流水库存项地点） | 实现从库存流水一键反查销售订单 | FK -> sales_order(order_no) |

#### 表 38：收货记账来源（`ledger_src_receipt`）

- **数据结构名**：收货记账来源（英文物理表名：`ledger_src_receipt`，对应 DFD 数据存储：D7）
- **含义说明**：库存流水四路溯源子表之二，将“收货入库”流水1:1绑定至来源合格实收明细行。
- **组成**：｛流水号(`ledger_id`)，验收单号(`receipt_no`)，行号(`line_no`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **流水号** | `ledger_id` | 关联的收货入库库存流水号 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 stock_ledger.ledger_id（change_type='收货入库'） | 1:1绑定库存流水，且与其他3张来源表互斥 | PK + FK -> stock_ledger(ledger_id)；trg_lsrec_bi_mutex 校验四选一互斥 |
| **验收单号** | `receipt_no` | 触发该笔入库流水的到货验收单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 goods_receipt_item.receipt_no | 复合外键第1列 | FK1 -> goods_receipt_item(receipt_no, line_no) |
| **行号** | `line_no` | 触发该笔入库流水的合格实收明细行号 | `INT` | 4字节 (32位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 goods_receipt_item.line_no（line_result='合格'） | 复合外键第2列，地点与建档批次须与流水库存项一致 | FK2 -> goods_receipt_item(receipt_no, line_no) |

#### 表 39：退货记账来源（`ledger_src_return`）

- **数据结构名**：退货记账来源（英文物理表名：`ledger_src_return`，对应 DFD 数据存储：D7）
- **含义说明**：库存流水四路溯源子表之三，通过备选键return_item_id将“退货入库/退货报损”流水绑定至退货明细行。
- **组成**：｛流水号(`ledger_id`)，退货行标识(`return_item_id`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **流水号** | `ledger_id` | 关联的退货处置库存流水号 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 stock_ledger.ledger_id（change_type∈{'退货入库','退货报损'}） | 1:1绑定库存流水，且与其他3张来源表互斥 | PK + FK -> stock_ledger(ledger_id)；trg_lsret_bi_mutex 校验四选一互斥 |
| **退货行标识** | `return_item_id` | 触发该笔退货入库或退货报损流水的退货明细备选键 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 return_item.return_item_id | 与退款分摊表保持完全一致的单列AK引用口径（已锁定口径2） | FK -> return_item(return_item_id) |

#### 表 40：调整记账来源（`ledger_src_adjustment`）

- **数据结构名**：调整记账来源（英文物理表名：`ledger_src_adjustment`，对应 DFD 数据存储：D7）
- **含义说明**：库存流水四路溯源子表之四，将“盘盈/盘亏/报损”流水1:1绑定至来源库存调整单。
- **组成**：｛流水号(`ledger_id`)，调整单号(`adjustment_no`)｝

| 数据项名 | 别名（英文列名） | 数据项含义说明 | 数据类型 | 长度/精度 | 可空 / 默认值 | 取值范围 | 取值含义 | 与其他数据项的逻辑关系 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **流水号** | `ledger_id` | 关联的盘点或日常报损库存流水号 | `BIGINT` | 8字节 (64位有符号整数) | 非空 (NOT NULL) / 无默认 | 存在于 stock_ledger.ledger_id（change_type∈{'盘盈','盘亏','报损'}） | 1:1绑定库存流水，且与其他3张来源表互斥 | PK + FK -> stock_ledger(ledger_id)；trg_lsadj_bi_mutex 校验四选一互斥 |
| **调整单号** | `adjustment_no` | 触发该笔流水的库存调整单号 | `VARCHAR` | 24 | 非空 (NOT NULL) / 无默认 | 存在于 stock_adjustment.adjustment_no | 调整单地点须等于流水库存项地点 | FK -> stock_adjustment(adjustment_no) |

---

## 四、“存快照、算派生”——不落物理列的 11 项派生数据项计算字典（对照 3.4 节）

为彻底消除冗余列引起的更新异常（遵循 3NF / BCNF），概念 ER 图中呈现的以下 11 项可计算属性**不落为冗余物理列**，全部在 `03_views_functions_triggers_procs.sql` 中通过视图或函数实时推导，且在多表汇总时严格执行**“先按各自粒度独立 `GROUP BY` 聚合，再 `LEFT JOIN` 外连接补零”**：

| 序号 | 派生数据项名 | 英文视图/函数输出名 | 逻辑归属业务对象 | 承载视图 / 自定义函数 | 实时推导逻辑与防重复求和规则 |
| :---: | :--- | :--- | :--- | :--- | :--- |
| 1 | **地点类型** | `location_type` | 库存地点 | `v_location_type` / `fn_location_type` | 左连接 `store` 与 `cloud_warehouse` 子表：命中 `store` 为 `'门店'`，命中 `cloud_warehouse` 为 `'云仓'`。 |
| 2 | **订单渠道** | `order_channel` | 销售订单 | `v_order_summary` | 按 `sales_order.fulfill_location_id` 所属地点类型推导：门店为 `'线下门店'`，云仓为 `'线上云仓'`。 |
| 3 | **顾客类型** | `customer_type` | 销售订单 | `v_order_summary` | 基于 C08 身份互斥列推导：`card_no IS NOT NULL` 为 `'会员'`，`buyer_id IS NOT NULL` 为 `'非会员'`。 |
| 4 | **价格类型** | `price_type` | 销售订单 | `v_order_summary` | 与顾客类型联动：`card_no` 非空适用 `'会员价'`，否则适用 `'非会员价'`；实际单价以明细 `deal_price` 快照为准。 |
| 5 | **订单实收金额** | `paid_amount` | 销售订单 | `v_order_summary` / `fn_order_paid_amount` | 对 `payment_record` 筛选 `payment_status = '支付成功'` 按 `order_no` 独立求和（保持退款前口径，无成功支付补 `0.00`）。 |
| 6 | **销售批次登记来源** | `registration_source` | 实际销售批次 | `v_sales_batch_source` | 按关联库存项所在地点类型还原：门店出货为 `'收银结账'`，云仓出货为 `'拣货出库'`。 |
| 7 | **退货单渠道与退款总额** | `return_channel`、`refund_amount` | 退货单 | `v_return_summary` | 退货渠道一律按**原销售订单**履约地点还原（线上单即便退回门店仍为 `'线上退货'`）；退款总额按 `refund_record` 中 `'退款成功'` 独立求和。 |
| 8 | **订单行已退数量** | `returned_qty` | 订单明细 | `v_order_item_return_stats` | 仅汇总状态为 `'已结算'` 的退货单下 `return_item.approved_qty`（先按订单行独立聚合，即便同一退货行分多笔退款也只计 1 次）。 |
| 9 | **订单行已退金额** | `returned_amount` | 订单明细 | `v_order_item_return_stats` | 经 `refund_allocation` → `refund_record('退款成功')` → `return_item` → `sales_batch_allocation` 按订单行独立求和后左连接补零。 |
| 10 | **采购明细已收数量** | `received_qty` | 采购明细 | `v_po_item_received` | 仅汇总 `goods_receipt_item` 中 `line_result = '合格'` 的 `received_qty`（拒收行单独统计为 `rejected_qty`，不计入已收量）。 |
| 11 | **批次预占量与可售余额** | `reserved_qty`、`available_qty` | 批次库存 | `v_batch_inventory_available` / `fn_get_batch_available` | `reserved_qty` 汇总该 `stock_item_id` 下 `reservation_status = '有效'` 的预占量（无则补 0）；`available_qty = on_hand_qty - reserved_qty`。 |
