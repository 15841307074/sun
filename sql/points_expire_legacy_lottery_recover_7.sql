-- 项目 10，7 号分表。仅处理已查证的历史非商品 +20 流水，保留原 ID 和创建时间。
-- 先运行 points_expire_legacy_lottery_check_7.sql 核实来源。使用独立空闲连接，停该会员积分写入并备份原明细。
-- 同一批必须全部是实际扣 20 或全部是实际奖励 20，不能仅凭余额决定类型。混合情况另行逐笔核对。
SET @member_id = NULL;
SET @verified_ids = '';     -- 完整 points_log_id，用英文逗号分隔，不带空格
SET @kind = '';             -- DEBIT 实扣 20，EARN 实奖 20。不得为通过校验而选 EARN
SET @apply = 0;             -- 0 预演，核对无误且 READY 后才可改为 1 整段重跑

SET @account = NULL, @frozen = NULL, @carry = 0, @ready = 0;
SET @matched = 0, @bad = NULL, @net = NULL, @credit = NULL, @frozen_log = NULL;
SET @expected = 1 + LENGTH(@verified_ids) - LENGTH(REPLACE(@verified_ids, ',', ''));
START TRANSACTION;
SELECT member_integral, freeze_points INTO @account, @frozen
FROM wx_member_7
WHERE business_id=10 AND sharding_value=7 AND member_id=@member_id AND deleted=0
FOR UPDATE;

-- 留存修正前的明细，不能只看汇总数。
SELECT points_log_id, member_id, product_id, log_code, points_type, points_change, create_time
FROM points_log_7
WHERE business_id=10 AND sharding_value=7 AND member_id=@member_id AND deleted=0
  AND points_type=2 AND points_change>0
FOR UPDATE;

SELECT COALESCE(MAX(net_points-expired_without_log_points),0) INTO @carry
FROM points_log_archive_7 WHERE business_id=10 AND member_id=@member_id FOR UPDATE;

-- 模拟修正，按新版任务口径校验全量流水。冻结单算，退回和未结算获取才可分配。
SELECT SUM(hit),
       SUM(CASE WHEN amount IS NULL OR typ IS NULL OR typ NOT IN (1,2,3,4,5,6)
                     OR (typ<>4 AND create_time IS NULL)
                     OR (typ IN (1,4,6) AND amount<0) OR (typ IN (2,5) AND amount>0)
                     OR (typ=3 AND amount>=0) THEN 1 ELSE 0 END),
       @carry+SUM(IF(typ<>4,amount,0)),
       SUM(IF(typ=6 OR (typ=1 AND expire_settled_at IS NULL),amount,0)),
       SUM(IF(typ=4,amount,0))
INTO @matched, @bad, @net, @credit, @frozen_log
FROM (
    SELECT hit, create_time, expire_settled_at,
           IF(hit AND @kind='EARN',1,points_type) AS typ,
           IF(hit AND @kind='DEBIT',-20,points_change) AS amount
    FROM (
        SELECT points_type, points_change, create_time, expire_settled_at,
               IF(points_type=2 AND points_change=20 AND is_points_product=2
                  AND points_log_status=1 AND expire_settled_at IS NULL
                  AND FIND_IN_SET(CAST(points_log_id AS CHAR),@verified_ids)>0,1,0) AS hit
        FROM points_log_7
        WHERE business_id=10 AND sharding_value=7 AND member_id=@member_id AND deleted=0
        FOR UPDATE
    ) original_rows
) simulated;

SET @ready = COALESCE(@member_id>0 AND MOD(@member_id,10)=7
    AND @verified_ids REGEXP '^[0-9]+(,[0-9]+)*$' AND @kind IN ('DEBIT','EARN')
    AND @matched=@expected AND @bad=0 AND @net BETWEEN 0 AND 2147483647
    AND @net<=@credit AND @net=@account AND @frozen_log=@frozen
    AND @net+@frozen_log<=9223372036854775807,0);
SELECT IF(@ready,'READY','BLOCKED') AS precheck, @matched AS matched_rows, @bad AS invalid_rows,
       @account AS member_available, @net AS simulated_available, @account-@net AS unexplained_gap,
       @credit AS open_credit, @frozen AS member_frozen, @frozen_log AS ledger_frozen;

-- 只改已核实的原流水，不改会员余额、冻结积分或归档，不生成无来源的补分。
UPDATE points_log_7
SET points_type=IF(@kind='EARN',1,2), points_change=IF(@kind='DEBIT',-20,20), update_time=NOW()
WHERE @apply=1 AND @ready=1 AND business_id=10 AND sharding_value=7 AND member_id=@member_id
  AND deleted=0 AND points_type=2 AND points_change=20 AND is_points_product=2
  AND points_log_status=1 AND expire_settled_at IS NULL
  AND FIND_IN_SET(CAST(points_log_id AS CHAR),@verified_ids)>0;
SET @changed = ROW_COUNT();
COMMIT;
SELECT @changed AS changed_rows, IF(@apply=1 AND @ready=1 AND @changed=@expected,'APPLIED','NOT_APPLIED') AS result;
