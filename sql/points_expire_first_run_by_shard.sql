-- 项目10首次历史积分清理：按物理分表 0 到 9 顺序执行（MySQL 5.7/8.0）。
-- 可整份执行，或单独选中某个“号分表”标题到下一标题前的全部 SQL；同一段使用同一连接。单独补跑请用新连接，避免复用上次的 @expiry_cutoff。
-- 每个分表一次事务；请在积分写入已暂停的维护窗口执行，确保会员、流水和归档表均为 InnoDB。
-- 使用空闲的自动提交连接，客户端设置遇到 SQL 错误立即停止。如有错误在原连接执行 ROLLBACK，再重跑该段。
-- 已提交分表不会因后续分表失败而回滚。对账未通过的分表自动回滚，查看每段“事务结果”。
-- 大分表会持有候选会员行锁直到本段结束，并使用 InnoDB 临时空间和 undo。冻结及有余额的退回流水继续在线。
-- 上海时间每月 28 日零点切换周期，取最近已到的 28 日零点减一年，只选严格早于该截止点的流水。
-- 减 27 天定位所属结算月，确保 1～27 日补跑沿用上个周期。
SET @expiry_cutoff = DATE_FORMAT(UTC_TIMESTAMP() + INTERVAL 8 HOUR - INTERVAL 27 DAY, '%Y-%m-28') - INTERVAL 1 YEAR;

-- ==================== 0 号分表 ====================
-- 1. 找出有旧流水的会员。临时表仅存在于当前连接，单段可独立执行。
SET @expiry_cutoff = COALESCE(@expiry_cutoff, DATE_FORMAT(UTC_TIMESTAMP() + INTERVAL 8 HOUR - INTERVAL 27 DAY, '%Y-%m-28') - INTERVAL 1 YEAR);
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;
CREATE TEMPORARY TABLE exp_members (member_id BIGINT PRIMARY KEY) ENGINE=InnoDB;
INSERT INTO exp_members
SELECT DISTINCT member_id FROM points_log_0
WHERE business_id=10 AND sharding_value=0 AND deleted=0 AND create_time<@expiry_cutoff
  AND points_type IN (1,2,3,5,6) AND member_id>0 AND MOD(member_id,10)=0;

CREATE TEMPORARY TABLE exp_accounts (
    member_id BIGINT PRIMARY KEY, member_integral INT, integral_frozen BIGINT, freeze_points BIGINT
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_book (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0), open_credit DECIMAL(65,0), recent_credit DECIMAL(65,0), bad BIGINT, old_count BIGINT, carry DECIMAL(65,0), available DECIMAL(65,0), old_balance DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_refunds (
    id BIGINT PRIMARY KEY, member_id BIGINT, retained DECIMAL(65,0), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_move (
    id BIGINT PRIMARY KEY, member_id BIGINT, k INT, amount BIGINT, st INT, t DATETIME(6), settled DATETIME(6), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_plan (
    member_id BIGINT PRIMARY KEY, cnt BIGINT, net DECIMAL(65,0), display_net DECIMAL(65,0), earned DECIMAL(65,0), spent DECIMAL(65,0), legacy_expired DECIMAL(65,0), refunded DECIMAL(65,0), first_time DATETIME(6), last_time DATETIME(6), expiry DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_after (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0)
) ENGINE=InnoDB;

SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
INSERT INTO exp_accounts
SELECT m.member_id, m.member_integral, m.integral_frozen, m.freeze_points
FROM exp_members c STRAIGHT_JOIN wx_member_0 m ON m.member_id=c.member_id
WHERE m.business_id=10 AND m.sharding_value=0 AND m.deleted=0
ORDER BY m.member_id FOR UPDATE;

-- 2. 同一会员一次汇总完整在线账本。可用含历史结转，冻结单独核对。
INSERT INTO exp_book
SELECT q.*, COALESCE(a.archived_count,0) AS old_count,
       COALESCE(a.net_points-a.expired_without_log_points,0) AS carry,
       q.live+COALESCE(a.net_points-a.expired_without_log_points,0) AS available,
       GREATEST(0,q.live+COALESCE(a.net_points-a.expired_without_log_points,0)-q.recent_credit) AS old_balance
FROM (
    SELECT p.member_id,
           SUM(IF(p.points_type<>4,p.points_change,0)) AS live,
           SUM(IF(p.points_type=4,p.points_change,0)) AS frozen,
           SUM(IF((p.points_type=1 AND p.expire_settled_at IS NULL) OR p.points_type=6,p.points_change,0)) AS open_credit,
           SUM(IF(p.create_time>=@expiry_cutoff AND ((p.points_type=1 AND p.expire_settled_at IS NULL)
                  OR p.points_type=6),p.points_change,0)) AS recent_credit,
           SUM(p.points_change IS NULL OR p.points_type IS NULL OR p.points_type NOT IN (1,2,3,4,5,6)
               OR (p.points_type<>4 AND p.create_time IS NULL) OR (p.points_type IN (1,4,6) AND p.points_change<0)
               OR (p.points_type IN (2,5) AND p.points_change>0) OR (p.points_type=3 AND p.points_change>=0)) AS bad
    FROM exp_accounts m STRAIGHT_JOIN points_log_0 p
      ON p.business_id=10 AND p.sharding_value=0 AND p.member_id=m.member_id AND p.deleted=0
    GROUP BY p.member_id
) q LEFT JOIN points_log_archive_0 a ON a.business_id=10 AND a.member_id=q.member_id;

-- 按创建时间、流水ID从新到旧分配可用余额。只对旧退回计算其前面的入账，
-- 未用完的退回整条保留；其占用的余额从本次应过期的旧积分中扣除。
INSERT INTO exp_refunds
SELECT r.points_log_id AS id,r.member_id,
       LEAST(r.points_change,GREATEST(0,b.old_balance-COALESCE(SUM(n.points_change),0))) AS retained
FROM exp_book b JOIN points_log_0 r ON r.member_id=b.member_id
  AND r.business_id=10 AND r.sharding_value=0 AND r.deleted=0 AND r.points_type=6
  AND r.points_change>0 AND r.create_time<@expiry_cutoff
LEFT JOIN points_log_0 n ON n.member_id=r.member_id AND n.business_id=10 AND n.sharding_value=0 AND n.deleted=0
  AND n.create_time<@expiry_cutoff AND (n.create_time>r.create_time OR (n.create_time=r.create_time AND n.points_log_id>r.points_log_id))
  AND (n.points_type=6 OR (n.points_type=1 AND n.expire_settled_at IS NULL))
WHERE b.bad=0 AND b.old_balance>0 AND b.available BETWEEN 0 AND 2147483647
  AND b.available<=b.open_credit AND b.available+b.frozen<=9223372036854775807
GROUP BY r.points_log_id,r.member_id,r.points_change,b.old_balance;

INSERT INTO exp_move
SELECT p.points_log_id AS id,p.member_id,p.points_type AS k,p.points_change AS amount,
       p.points_log_status AS st,p.create_time AS t,p.expire_settled_at AS settled
FROM exp_book b JOIN points_log_0 p ON p.member_id=b.member_id
  AND p.business_id=10 AND p.sharding_value=0 AND p.deleted=0
LEFT JOIN exp_refunds r ON r.id=p.points_log_id
WHERE p.create_time<@expiry_cutoff AND p.points_type IN (1,2,3,5,6) AND COALESCE(r.retained,0)=0
  AND b.bad=0 AND b.available BETWEEN 0 AND 2147483647 AND b.available<=b.open_credit
  AND b.available+b.frozen<=9223372036854775807;

INSERT INTO exp_plan
SELECT x.*, b.old_balance-COALESCE(r.retained,0) AS expiry
FROM (
    SELECT member_id,COUNT(*) AS cnt,SUM(amount) AS net,SUM(IF(st<>3,amount,0)) AS display_net,
           SUM(IF(k=1,amount,0)) AS earned,-SUM(IF(k IN (2,5),amount,0)) AS spent,
           -SUM(IF(k=3,amount,0)) AS legacy_expired,SUM(IF(k=6,amount,0)) AS refunded,
           MIN(t) AS first_time,MAX(t) AS last_time
    FROM exp_move GROUP BY member_id
) x JOIN exp_book b ON b.member_id=x.member_id
LEFT JOIN (SELECT member_id,SUM(retained) AS retained FROM exp_refunds GROUP BY member_id) r ON r.member_id=x.member_id;

-- 3. 整表集合更新：修正可用和冻结余额，扣此次过期，累计积分最低为零。
UPDATE wx_member_0 m JOIN exp_plan x ON x.member_id=m.member_id
JOIN exp_book b ON b.member_id=m.member_id
SET m.member_integral=b.available-x.expiry, m.freeze_points=b.frozen,
    m.integral_frozen=IF(x.expiry=0,m.integral_frozen,GREATEST(0,CAST(m.integral_frozen AS DECIMAL(65,0))-x.expiry)),
    m.update_time=NOW()
WHERE m.business_id=10 AND m.sharding_value=0 AND m.deleted=0
  AND (x.expiry>0 OR m.member_integral<>b.available OR NOT(m.freeze_points<=>b.frozen));

INSERT INTO points_log_archive_0
    (business_id,member_id,shard_no,archived_count,earned_points,spent_points,expired_points,
     refund_points,other_net_points,net_points,display_net_points,expired_without_log_points,first_source_time,last_source_time)
SELECT 10,x.member_id,0,x.cnt,x.earned,x.spent,x.legacy_expired,x.refunded,0,x.net,x.display_net,x.expiry,x.first_time,x.last_time
FROM exp_plan x WHERE TRUE
ON DUPLICATE KEY UPDATE
    first_source_time=IF(archived_count=0,VALUES(first_source_time),LEAST(first_source_time,VALUES(first_source_time))),
    last_source_time=IF(archived_count=0,VALUES(last_source_time),GREATEST(last_source_time,VALUES(last_source_time))),
    archived_count=archived_count+VALUES(archived_count),earned_points=earned_points+VALUES(earned_points),
    spent_points=spent_points+VALUES(spent_points),expired_points=expired_points+VALUES(expired_points),
    refund_points=refund_points+VALUES(refund_points),net_points=net_points+VALUES(net_points),
    display_net_points=display_net_points+VALUES(display_net_points),
    expired_without_log_points=expired_without_log_points+VALUES(expired_without_log_points);

DELETE p FROM exp_move x STRAIGHT_JOIN points_log_0 p ON p.points_log_id=x.id
WHERE p.business_id=10 AND p.sharding_value=0 AND p.deleted=0 AND p.member_id=x.member_id
  AND p.points_type=x.k AND p.points_change=x.amount AND p.create_time=x.t AND p.create_time<@expiry_cutoff
  AND p.points_log_status<=>x.st AND p.expire_settled_at<=>x.settled;
SET @removed=ROW_COUNT();

-- 4. 从物理表重新对账，整段核对成功才提交。异常账本和找不到的会员没有进入写入计划。
INSERT INTO exp_after
SELECT x.member_id,COALESCE(SUM(IF(p.points_type<>4,p.points_change,0)),0) AS live,
       COALESCE(SUM(IF(p.points_type=4,p.points_change,0)),0) AS frozen
FROM exp_plan x LEFT JOIN points_log_0 p ON p.business_id=10 AND p.sharding_value=0 AND p.deleted=0 AND p.member_id=x.member_id
GROUP BY x.member_id;
SELECT COUNT(*) INTO @mismatches FROM exp_plan x JOIN exp_book b ON b.member_id=x.member_id
JOIN exp_accounts orig ON orig.member_id=x.member_id JOIN exp_after t ON t.member_id=x.member_id
LEFT JOIN wx_member_0 m ON m.member_id=x.member_id AND m.business_id=10 AND m.sharding_value=0 AND m.deleted=0
LEFT JOIN points_log_archive_0 a ON a.business_id=10 AND a.member_id=x.member_id
WHERE a.member_id IS NULL OR m.member_id IS NULL OR a.archived_count<>b.old_count+x.cnt
   OR a.net_points-a.expired_without_log_points<>b.carry+x.net-x.expiry
   OR m.member_integral<>b.available-x.expiry OR m.member_integral<>t.live+a.net_points-a.expired_without_log_points
   OR NOT(m.freeze_points<=>b.frozen) OR t.frozen<>b.frozen
   OR NOT(m.integral_frozen<=>IF(x.expiry=0,orig.integral_frozen,GREATEST(0,CAST(orig.integral_frozen AS DECIMAL(65,0))-x.expiry)));
SELECT COUNT(*),COALESCE(SUM(cnt),0),COALESCE(SUM(expiry),0) INTO @handled,@planned,@expired FROM exp_plan;
SELECT COUNT(*) INTO @bad_books FROM exp_book WHERE bad>0 OR available NOT BETWEEN 0 AND 2147483647
  OR available>open_credit OR available+frozen>9223372036854775807;
SELECT (SELECT COUNT(*) FROM exp_members)-(SELECT COUNT(*) FROM exp_accounts) INTO @missing;
SET @finish=IF(@mismatches=0 AND @removed=@planned,'COMMIT','ROLLBACK');
PREPARE expiry_finish FROM @finish;
EXECUTE expiry_finish;
DEALLOCATE PREPARE expiry_finish;
SELECT 0 AS 分表,@expiry_cutoff AS 截止时间,@finish AS 事务结果,@mismatches AS 对账异常人数,
       @bad_books AS 跳过异常账本人数,@missing AS 缺少会员人数,
       IF(@finish='COMMIT',@handled,0) AS 实际处理会员,IF(@finish='COMMIT',@removed,0) AS 实际归档条数,
       IF(@finish='COMMIT',@expired,0) AS 实际过期积分;
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;

-- ==================== 1 号分表 ====================
-- 1. 找出有旧流水的会员。临时表仅存在于当前连接，单段可独立执行。
SET @expiry_cutoff = COALESCE(@expiry_cutoff, DATE_FORMAT(UTC_TIMESTAMP() + INTERVAL 8 HOUR - INTERVAL 27 DAY, '%Y-%m-28') - INTERVAL 1 YEAR);
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;
CREATE TEMPORARY TABLE exp_members (member_id BIGINT PRIMARY KEY) ENGINE=InnoDB;
INSERT INTO exp_members
SELECT DISTINCT member_id FROM points_log_1
WHERE business_id=10 AND sharding_value=1 AND deleted=0 AND create_time<@expiry_cutoff
  AND points_type IN (1,2,3,5,6) AND member_id>0 AND MOD(member_id,10)=1;

CREATE TEMPORARY TABLE exp_accounts (
    member_id BIGINT PRIMARY KEY, member_integral INT, integral_frozen BIGINT, freeze_points BIGINT
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_book (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0), open_credit DECIMAL(65,0), recent_credit DECIMAL(65,0), bad BIGINT, old_count BIGINT, carry DECIMAL(65,0), available DECIMAL(65,0), old_balance DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_refunds (
    id BIGINT PRIMARY KEY, member_id BIGINT, retained DECIMAL(65,0), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_move (
    id BIGINT PRIMARY KEY, member_id BIGINT, k INT, amount BIGINT, st INT, t DATETIME(6), settled DATETIME(6), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_plan (
    member_id BIGINT PRIMARY KEY, cnt BIGINT, net DECIMAL(65,0), display_net DECIMAL(65,0), earned DECIMAL(65,0), spent DECIMAL(65,0), legacy_expired DECIMAL(65,0), refunded DECIMAL(65,0), first_time DATETIME(6), last_time DATETIME(6), expiry DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_after (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0)
) ENGINE=InnoDB;

SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
INSERT INTO exp_accounts
SELECT m.member_id, m.member_integral, m.integral_frozen, m.freeze_points
FROM exp_members c STRAIGHT_JOIN wx_member_1 m ON m.member_id=c.member_id
WHERE m.business_id=10 AND m.sharding_value=1 AND m.deleted=0
ORDER BY m.member_id FOR UPDATE;

-- 2. 同一会员一次汇总完整在线账本。可用含历史结转，冻结单独核对。
INSERT INTO exp_book
SELECT q.*, COALESCE(a.archived_count,0) AS old_count,
       COALESCE(a.net_points-a.expired_without_log_points,0) AS carry,
       q.live+COALESCE(a.net_points-a.expired_without_log_points,0) AS available,
       GREATEST(0,q.live+COALESCE(a.net_points-a.expired_without_log_points,0)-q.recent_credit) AS old_balance
FROM (
    SELECT p.member_id,
           SUM(IF(p.points_type<>4,p.points_change,0)) AS live,
           SUM(IF(p.points_type=4,p.points_change,0)) AS frozen,
           SUM(IF((p.points_type=1 AND p.expire_settled_at IS NULL) OR p.points_type=6,p.points_change,0)) AS open_credit,
           SUM(IF(p.create_time>=@expiry_cutoff AND ((p.points_type=1 AND p.expire_settled_at IS NULL)
                  OR p.points_type=6),p.points_change,0)) AS recent_credit,
           SUM(p.points_change IS NULL OR p.points_type IS NULL OR p.points_type NOT IN (1,2,3,4,5,6)
               OR (p.points_type<>4 AND p.create_time IS NULL) OR (p.points_type IN (1,4,6) AND p.points_change<0)
               OR (p.points_type IN (2,5) AND p.points_change>0) OR (p.points_type=3 AND p.points_change>=0)) AS bad
    FROM exp_accounts m STRAIGHT_JOIN points_log_1 p
      ON p.business_id=10 AND p.sharding_value=1 AND p.member_id=m.member_id AND p.deleted=0
    GROUP BY p.member_id
) q LEFT JOIN points_log_archive_1 a ON a.business_id=10 AND a.member_id=q.member_id;

-- 按创建时间、流水ID从新到旧分配可用余额。只对旧退回计算其前面的入账，
-- 未用完的退回整条保留；其占用的余额从本次应过期的旧积分中扣除。
INSERT INTO exp_refunds
SELECT r.points_log_id AS id,r.member_id,
       LEAST(r.points_change,GREATEST(0,b.old_balance-COALESCE(SUM(n.points_change),0))) AS retained
FROM exp_book b JOIN points_log_1 r ON r.member_id=b.member_id
  AND r.business_id=10 AND r.sharding_value=1 AND r.deleted=0 AND r.points_type=6
  AND r.points_change>0 AND r.create_time<@expiry_cutoff
LEFT JOIN points_log_1 n ON n.member_id=r.member_id AND n.business_id=10 AND n.sharding_value=1 AND n.deleted=0
  AND n.create_time<@expiry_cutoff AND (n.create_time>r.create_time OR (n.create_time=r.create_time AND n.points_log_id>r.points_log_id))
  AND (n.points_type=6 OR (n.points_type=1 AND n.expire_settled_at IS NULL))
WHERE b.bad=0 AND b.old_balance>0 AND b.available BETWEEN 0 AND 2147483647
  AND b.available<=b.open_credit AND b.available+b.frozen<=9223372036854775807
GROUP BY r.points_log_id,r.member_id,r.points_change,b.old_balance;

INSERT INTO exp_move
SELECT p.points_log_id AS id,p.member_id,p.points_type AS k,p.points_change AS amount,
       p.points_log_status AS st,p.create_time AS t,p.expire_settled_at AS settled
FROM exp_book b JOIN points_log_1 p ON p.member_id=b.member_id
  AND p.business_id=10 AND p.sharding_value=1 AND p.deleted=0
LEFT JOIN exp_refunds r ON r.id=p.points_log_id
WHERE p.create_time<@expiry_cutoff AND p.points_type IN (1,2,3,5,6) AND COALESCE(r.retained,0)=0
  AND b.bad=0 AND b.available BETWEEN 0 AND 2147483647 AND b.available<=b.open_credit
  AND b.available+b.frozen<=9223372036854775807;

INSERT INTO exp_plan
SELECT x.*, b.old_balance-COALESCE(r.retained,0) AS expiry
FROM (
    SELECT member_id,COUNT(*) AS cnt,SUM(amount) AS net,SUM(IF(st<>3,amount,0)) AS display_net,
           SUM(IF(k=1,amount,0)) AS earned,-SUM(IF(k IN (2,5),amount,0)) AS spent,
           -SUM(IF(k=3,amount,0)) AS legacy_expired,SUM(IF(k=6,amount,0)) AS refunded,
           MIN(t) AS first_time,MAX(t) AS last_time
    FROM exp_move GROUP BY member_id
) x JOIN exp_book b ON b.member_id=x.member_id
LEFT JOIN (SELECT member_id,SUM(retained) AS retained FROM exp_refunds GROUP BY member_id) r ON r.member_id=x.member_id;

-- 3. 整表集合更新：修正可用和冻结余额，扣此次过期，累计积分最低为零。
UPDATE wx_member_1 m JOIN exp_plan x ON x.member_id=m.member_id
JOIN exp_book b ON b.member_id=m.member_id
SET m.member_integral=b.available-x.expiry, m.freeze_points=b.frozen,
    m.integral_frozen=IF(x.expiry=0,m.integral_frozen,GREATEST(0,CAST(m.integral_frozen AS DECIMAL(65,0))-x.expiry)),
    m.update_time=NOW()
WHERE m.business_id=10 AND m.sharding_value=1 AND m.deleted=0
  AND (x.expiry>0 OR m.member_integral<>b.available OR NOT(m.freeze_points<=>b.frozen));

INSERT INTO points_log_archive_1
    (business_id,member_id,shard_no,archived_count,earned_points,spent_points,expired_points,
     refund_points,other_net_points,net_points,display_net_points,expired_without_log_points,first_source_time,last_source_time)
SELECT 10,x.member_id,1,x.cnt,x.earned,x.spent,x.legacy_expired,x.refunded,0,x.net,x.display_net,x.expiry,x.first_time,x.last_time
FROM exp_plan x WHERE TRUE
ON DUPLICATE KEY UPDATE
    first_source_time=IF(archived_count=0,VALUES(first_source_time),LEAST(first_source_time,VALUES(first_source_time))),
    last_source_time=IF(archived_count=0,VALUES(last_source_time),GREATEST(last_source_time,VALUES(last_source_time))),
    archived_count=archived_count+VALUES(archived_count),earned_points=earned_points+VALUES(earned_points),
    spent_points=spent_points+VALUES(spent_points),expired_points=expired_points+VALUES(expired_points),
    refund_points=refund_points+VALUES(refund_points),net_points=net_points+VALUES(net_points),
    display_net_points=display_net_points+VALUES(display_net_points),
    expired_without_log_points=expired_without_log_points+VALUES(expired_without_log_points);

DELETE p FROM exp_move x STRAIGHT_JOIN points_log_1 p ON p.points_log_id=x.id
WHERE p.business_id=10 AND p.sharding_value=1 AND p.deleted=0 AND p.member_id=x.member_id
  AND p.points_type=x.k AND p.points_change=x.amount AND p.create_time=x.t AND p.create_time<@expiry_cutoff
  AND p.points_log_status<=>x.st AND p.expire_settled_at<=>x.settled;
SET @removed=ROW_COUNT();

-- 4. 从物理表重新对账，整段核对成功才提交。异常账本和找不到的会员没有进入写入计划。
INSERT INTO exp_after
SELECT x.member_id,COALESCE(SUM(IF(p.points_type<>4,p.points_change,0)),0) AS live,
       COALESCE(SUM(IF(p.points_type=4,p.points_change,0)),0) AS frozen
FROM exp_plan x LEFT JOIN points_log_1 p ON p.business_id=10 AND p.sharding_value=1 AND p.deleted=0 AND p.member_id=x.member_id
GROUP BY x.member_id;
SELECT COUNT(*) INTO @mismatches FROM exp_plan x JOIN exp_book b ON b.member_id=x.member_id
JOIN exp_accounts orig ON orig.member_id=x.member_id JOIN exp_after t ON t.member_id=x.member_id
LEFT JOIN wx_member_1 m ON m.member_id=x.member_id AND m.business_id=10 AND m.sharding_value=1 AND m.deleted=0
LEFT JOIN points_log_archive_1 a ON a.business_id=10 AND a.member_id=x.member_id
WHERE a.member_id IS NULL OR m.member_id IS NULL OR a.archived_count<>b.old_count+x.cnt
   OR a.net_points-a.expired_without_log_points<>b.carry+x.net-x.expiry
   OR m.member_integral<>b.available-x.expiry OR m.member_integral<>t.live+a.net_points-a.expired_without_log_points
   OR NOT(m.freeze_points<=>b.frozen) OR t.frozen<>b.frozen
   OR NOT(m.integral_frozen<=>IF(x.expiry=0,orig.integral_frozen,GREATEST(0,CAST(orig.integral_frozen AS DECIMAL(65,0))-x.expiry)));
SELECT COUNT(*),COALESCE(SUM(cnt),0),COALESCE(SUM(expiry),0) INTO @handled,@planned,@expired FROM exp_plan;
SELECT COUNT(*) INTO @bad_books FROM exp_book WHERE bad>0 OR available NOT BETWEEN 0 AND 2147483647
  OR available>open_credit OR available+frozen>9223372036854775807;
SELECT (SELECT COUNT(*) FROM exp_members)-(SELECT COUNT(*) FROM exp_accounts) INTO @missing;
SET @finish=IF(@mismatches=0 AND @removed=@planned,'COMMIT','ROLLBACK');
PREPARE expiry_finish FROM @finish;
EXECUTE expiry_finish;
DEALLOCATE PREPARE expiry_finish;
SELECT 1 AS 分表,@expiry_cutoff AS 截止时间,@finish AS 事务结果,@mismatches AS 对账异常人数,
       @bad_books AS 跳过异常账本人数,@missing AS 缺少会员人数,
       IF(@finish='COMMIT',@handled,0) AS 实际处理会员,IF(@finish='COMMIT',@removed,0) AS 实际归档条数,
       IF(@finish='COMMIT',@expired,0) AS 实际过期积分;
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;

-- ==================== 2 号分表 ====================
-- 1. 找出有旧流水的会员。临时表仅存在于当前连接，单段可独立执行。
SET @expiry_cutoff = COALESCE(@expiry_cutoff, DATE_FORMAT(UTC_TIMESTAMP() + INTERVAL 8 HOUR - INTERVAL 27 DAY, '%Y-%m-28') - INTERVAL 1 YEAR);
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;
CREATE TEMPORARY TABLE exp_members (member_id BIGINT PRIMARY KEY) ENGINE=InnoDB;
INSERT INTO exp_members
SELECT DISTINCT member_id FROM points_log_2
WHERE business_id=10 AND sharding_value=2 AND deleted=0 AND create_time<@expiry_cutoff
  AND points_type IN (1,2,3,5,6) AND member_id>0 AND MOD(member_id,10)=2;

CREATE TEMPORARY TABLE exp_accounts (
    member_id BIGINT PRIMARY KEY, member_integral INT, integral_frozen BIGINT, freeze_points BIGINT
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_book (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0), open_credit DECIMAL(65,0), recent_credit DECIMAL(65,0), bad BIGINT, old_count BIGINT, carry DECIMAL(65,0), available DECIMAL(65,0), old_balance DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_refunds (
    id BIGINT PRIMARY KEY, member_id BIGINT, retained DECIMAL(65,0), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_move (
    id BIGINT PRIMARY KEY, member_id BIGINT, k INT, amount BIGINT, st INT, t DATETIME(6), settled DATETIME(6), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_plan (
    member_id BIGINT PRIMARY KEY, cnt BIGINT, net DECIMAL(65,0), display_net DECIMAL(65,0), earned DECIMAL(65,0), spent DECIMAL(65,0), legacy_expired DECIMAL(65,0), refunded DECIMAL(65,0), first_time DATETIME(6), last_time DATETIME(6), expiry DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_after (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0)
) ENGINE=InnoDB;

SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
INSERT INTO exp_accounts
SELECT m.member_id, m.member_integral, m.integral_frozen, m.freeze_points
FROM exp_members c STRAIGHT_JOIN wx_member_2 m ON m.member_id=c.member_id
WHERE m.business_id=10 AND m.sharding_value=2 AND m.deleted=0
ORDER BY m.member_id FOR UPDATE;

-- 2. 同一会员一次汇总完整在线账本。可用含历史结转，冻结单独核对。
INSERT INTO exp_book
SELECT q.*, COALESCE(a.archived_count,0) AS old_count,
       COALESCE(a.net_points-a.expired_without_log_points,0) AS carry,
       q.live+COALESCE(a.net_points-a.expired_without_log_points,0) AS available,
       GREATEST(0,q.live+COALESCE(a.net_points-a.expired_without_log_points,0)-q.recent_credit) AS old_balance
FROM (
    SELECT p.member_id,
           SUM(IF(p.points_type<>4,p.points_change,0)) AS live,
           SUM(IF(p.points_type=4,p.points_change,0)) AS frozen,
           SUM(IF((p.points_type=1 AND p.expire_settled_at IS NULL) OR p.points_type=6,p.points_change,0)) AS open_credit,
           SUM(IF(p.create_time>=@expiry_cutoff AND ((p.points_type=1 AND p.expire_settled_at IS NULL)
                  OR p.points_type=6),p.points_change,0)) AS recent_credit,
           SUM(p.points_change IS NULL OR p.points_type IS NULL OR p.points_type NOT IN (1,2,3,4,5,6)
               OR (p.points_type<>4 AND p.create_time IS NULL) OR (p.points_type IN (1,4,6) AND p.points_change<0)
               OR (p.points_type IN (2,5) AND p.points_change>0) OR (p.points_type=3 AND p.points_change>=0)) AS bad
    FROM exp_accounts m STRAIGHT_JOIN points_log_2 p
      ON p.business_id=10 AND p.sharding_value=2 AND p.member_id=m.member_id AND p.deleted=0
    GROUP BY p.member_id
) q LEFT JOIN points_log_archive_2 a ON a.business_id=10 AND a.member_id=q.member_id;

-- 按创建时间、流水ID从新到旧分配可用余额。只对旧退回计算其前面的入账，
-- 未用完的退回整条保留；其占用的余额从本次应过期的旧积分中扣除。
INSERT INTO exp_refunds
SELECT r.points_log_id AS id,r.member_id,
       LEAST(r.points_change,GREATEST(0,b.old_balance-COALESCE(SUM(n.points_change),0))) AS retained
FROM exp_book b JOIN points_log_2 r ON r.member_id=b.member_id
  AND r.business_id=10 AND r.sharding_value=2 AND r.deleted=0 AND r.points_type=6
  AND r.points_change>0 AND r.create_time<@expiry_cutoff
LEFT JOIN points_log_2 n ON n.member_id=r.member_id AND n.business_id=10 AND n.sharding_value=2 AND n.deleted=0
  AND n.create_time<@expiry_cutoff AND (n.create_time>r.create_time OR (n.create_time=r.create_time AND n.points_log_id>r.points_log_id))
  AND (n.points_type=6 OR (n.points_type=1 AND n.expire_settled_at IS NULL))
WHERE b.bad=0 AND b.old_balance>0 AND b.available BETWEEN 0 AND 2147483647
  AND b.available<=b.open_credit AND b.available+b.frozen<=9223372036854775807
GROUP BY r.points_log_id,r.member_id,r.points_change,b.old_balance;

INSERT INTO exp_move
SELECT p.points_log_id AS id,p.member_id,p.points_type AS k,p.points_change AS amount,
       p.points_log_status AS st,p.create_time AS t,p.expire_settled_at AS settled
FROM exp_book b JOIN points_log_2 p ON p.member_id=b.member_id
  AND p.business_id=10 AND p.sharding_value=2 AND p.deleted=0
LEFT JOIN exp_refunds r ON r.id=p.points_log_id
WHERE p.create_time<@expiry_cutoff AND p.points_type IN (1,2,3,5,6) AND COALESCE(r.retained,0)=0
  AND b.bad=0 AND b.available BETWEEN 0 AND 2147483647 AND b.available<=b.open_credit
  AND b.available+b.frozen<=9223372036854775807;

INSERT INTO exp_plan
SELECT x.*, b.old_balance-COALESCE(r.retained,0) AS expiry
FROM (
    SELECT member_id,COUNT(*) AS cnt,SUM(amount) AS net,SUM(IF(st<>3,amount,0)) AS display_net,
           SUM(IF(k=1,amount,0)) AS earned,-SUM(IF(k IN (2,5),amount,0)) AS spent,
           -SUM(IF(k=3,amount,0)) AS legacy_expired,SUM(IF(k=6,amount,0)) AS refunded,
           MIN(t) AS first_time,MAX(t) AS last_time
    FROM exp_move GROUP BY member_id
) x JOIN exp_book b ON b.member_id=x.member_id
LEFT JOIN (SELECT member_id,SUM(retained) AS retained FROM exp_refunds GROUP BY member_id) r ON r.member_id=x.member_id;

-- 3. 整表集合更新：修正可用和冻结余额，扣此次过期，累计积分最低为零。
UPDATE wx_member_2 m JOIN exp_plan x ON x.member_id=m.member_id
JOIN exp_book b ON b.member_id=m.member_id
SET m.member_integral=b.available-x.expiry, m.freeze_points=b.frozen,
    m.integral_frozen=IF(x.expiry=0,m.integral_frozen,GREATEST(0,CAST(m.integral_frozen AS DECIMAL(65,0))-x.expiry)),
    m.update_time=NOW()
WHERE m.business_id=10 AND m.sharding_value=2 AND m.deleted=0
  AND (x.expiry>0 OR m.member_integral<>b.available OR NOT(m.freeze_points<=>b.frozen));

INSERT INTO points_log_archive_2
    (business_id,member_id,shard_no,archived_count,earned_points,spent_points,expired_points,
     refund_points,other_net_points,net_points,display_net_points,expired_without_log_points,first_source_time,last_source_time)
SELECT 10,x.member_id,2,x.cnt,x.earned,x.spent,x.legacy_expired,x.refunded,0,x.net,x.display_net,x.expiry,x.first_time,x.last_time
FROM exp_plan x WHERE TRUE
ON DUPLICATE KEY UPDATE
    first_source_time=IF(archived_count=0,VALUES(first_source_time),LEAST(first_source_time,VALUES(first_source_time))),
    last_source_time=IF(archived_count=0,VALUES(last_source_time),GREATEST(last_source_time,VALUES(last_source_time))),
    archived_count=archived_count+VALUES(archived_count),earned_points=earned_points+VALUES(earned_points),
    spent_points=spent_points+VALUES(spent_points),expired_points=expired_points+VALUES(expired_points),
    refund_points=refund_points+VALUES(refund_points),net_points=net_points+VALUES(net_points),
    display_net_points=display_net_points+VALUES(display_net_points),
    expired_without_log_points=expired_without_log_points+VALUES(expired_without_log_points);

DELETE p FROM exp_move x STRAIGHT_JOIN points_log_2 p ON p.points_log_id=x.id
WHERE p.business_id=10 AND p.sharding_value=2 AND p.deleted=0 AND p.member_id=x.member_id
  AND p.points_type=x.k AND p.points_change=x.amount AND p.create_time=x.t AND p.create_time<@expiry_cutoff
  AND p.points_log_status<=>x.st AND p.expire_settled_at<=>x.settled;
SET @removed=ROW_COUNT();

-- 4. 从物理表重新对账，整段核对成功才提交。异常账本和找不到的会员没有进入写入计划。
INSERT INTO exp_after
SELECT x.member_id,COALESCE(SUM(IF(p.points_type<>4,p.points_change,0)),0) AS live,
       COALESCE(SUM(IF(p.points_type=4,p.points_change,0)),0) AS frozen
FROM exp_plan x LEFT JOIN points_log_2 p ON p.business_id=10 AND p.sharding_value=2 AND p.deleted=0 AND p.member_id=x.member_id
GROUP BY x.member_id;
SELECT COUNT(*) INTO @mismatches FROM exp_plan x JOIN exp_book b ON b.member_id=x.member_id
JOIN exp_accounts orig ON orig.member_id=x.member_id JOIN exp_after t ON t.member_id=x.member_id
LEFT JOIN wx_member_2 m ON m.member_id=x.member_id AND m.business_id=10 AND m.sharding_value=2 AND m.deleted=0
LEFT JOIN points_log_archive_2 a ON a.business_id=10 AND a.member_id=x.member_id
WHERE a.member_id IS NULL OR m.member_id IS NULL OR a.archived_count<>b.old_count+x.cnt
   OR a.net_points-a.expired_without_log_points<>b.carry+x.net-x.expiry
   OR m.member_integral<>b.available-x.expiry OR m.member_integral<>t.live+a.net_points-a.expired_without_log_points
   OR NOT(m.freeze_points<=>b.frozen) OR t.frozen<>b.frozen
   OR NOT(m.integral_frozen<=>IF(x.expiry=0,orig.integral_frozen,GREATEST(0,CAST(orig.integral_frozen AS DECIMAL(65,0))-x.expiry)));
SELECT COUNT(*),COALESCE(SUM(cnt),0),COALESCE(SUM(expiry),0) INTO @handled,@planned,@expired FROM exp_plan;
SELECT COUNT(*) INTO @bad_books FROM exp_book WHERE bad>0 OR available NOT BETWEEN 0 AND 2147483647
  OR available>open_credit OR available+frozen>9223372036854775807;
SELECT (SELECT COUNT(*) FROM exp_members)-(SELECT COUNT(*) FROM exp_accounts) INTO @missing;
SET @finish=IF(@mismatches=0 AND @removed=@planned,'COMMIT','ROLLBACK');
PREPARE expiry_finish FROM @finish;
EXECUTE expiry_finish;
DEALLOCATE PREPARE expiry_finish;
SELECT 2 AS 分表,@expiry_cutoff AS 截止时间,@finish AS 事务结果,@mismatches AS 对账异常人数,
       @bad_books AS 跳过异常账本人数,@missing AS 缺少会员人数,
       IF(@finish='COMMIT',@handled,0) AS 实际处理会员,IF(@finish='COMMIT',@removed,0) AS 实际归档条数,
       IF(@finish='COMMIT',@expired,0) AS 实际过期积分;
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;

-- ==================== 3 号分表 ====================
-- 1. 找出有旧流水的会员。临时表仅存在于当前连接，单段可独立执行。
SET @expiry_cutoff = COALESCE(@expiry_cutoff, DATE_FORMAT(UTC_TIMESTAMP() + INTERVAL 8 HOUR - INTERVAL 27 DAY, '%Y-%m-28') - INTERVAL 1 YEAR);
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;
CREATE TEMPORARY TABLE exp_members (member_id BIGINT PRIMARY KEY) ENGINE=InnoDB;
INSERT INTO exp_members
SELECT DISTINCT member_id FROM points_log_3
WHERE business_id=10 AND sharding_value=3 AND deleted=0 AND create_time<@expiry_cutoff
  AND points_type IN (1,2,3,5,6) AND member_id>0 AND MOD(member_id,10)=3;

CREATE TEMPORARY TABLE exp_accounts (
    member_id BIGINT PRIMARY KEY, member_integral INT, integral_frozen BIGINT, freeze_points BIGINT
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_book (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0), open_credit DECIMAL(65,0), recent_credit DECIMAL(65,0), bad BIGINT, old_count BIGINT, carry DECIMAL(65,0), available DECIMAL(65,0), old_balance DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_refunds (
    id BIGINT PRIMARY KEY, member_id BIGINT, retained DECIMAL(65,0), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_move (
    id BIGINT PRIMARY KEY, member_id BIGINT, k INT, amount BIGINT, st INT, t DATETIME(6), settled DATETIME(6), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_plan (
    member_id BIGINT PRIMARY KEY, cnt BIGINT, net DECIMAL(65,0), display_net DECIMAL(65,0), earned DECIMAL(65,0), spent DECIMAL(65,0), legacy_expired DECIMAL(65,0), refunded DECIMAL(65,0), first_time DATETIME(6), last_time DATETIME(6), expiry DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_after (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0)
) ENGINE=InnoDB;

SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
INSERT INTO exp_accounts
SELECT m.member_id, m.member_integral, m.integral_frozen, m.freeze_points
FROM exp_members c STRAIGHT_JOIN wx_member_3 m ON m.member_id=c.member_id
WHERE m.business_id=10 AND m.sharding_value=3 AND m.deleted=0
ORDER BY m.member_id FOR UPDATE;

-- 2. 同一会员一次汇总完整在线账本。可用含历史结转，冻结单独核对。
INSERT INTO exp_book
SELECT q.*, COALESCE(a.archived_count,0) AS old_count,
       COALESCE(a.net_points-a.expired_without_log_points,0) AS carry,
       q.live+COALESCE(a.net_points-a.expired_without_log_points,0) AS available,
       GREATEST(0,q.live+COALESCE(a.net_points-a.expired_without_log_points,0)-q.recent_credit) AS old_balance
FROM (
    SELECT p.member_id,
           SUM(IF(p.points_type<>4,p.points_change,0)) AS live,
           SUM(IF(p.points_type=4,p.points_change,0)) AS frozen,
           SUM(IF((p.points_type=1 AND p.expire_settled_at IS NULL) OR p.points_type=6,p.points_change,0)) AS open_credit,
           SUM(IF(p.create_time>=@expiry_cutoff AND ((p.points_type=1 AND p.expire_settled_at IS NULL)
                  OR p.points_type=6),p.points_change,0)) AS recent_credit,
           SUM(p.points_change IS NULL OR p.points_type IS NULL OR p.points_type NOT IN (1,2,3,4,5,6)
               OR (p.points_type<>4 AND p.create_time IS NULL) OR (p.points_type IN (1,4,6) AND p.points_change<0)
               OR (p.points_type IN (2,5) AND p.points_change>0) OR (p.points_type=3 AND p.points_change>=0)) AS bad
    FROM exp_accounts m STRAIGHT_JOIN points_log_3 p
      ON p.business_id=10 AND p.sharding_value=3 AND p.member_id=m.member_id AND p.deleted=0
    GROUP BY p.member_id
) q LEFT JOIN points_log_archive_3 a ON a.business_id=10 AND a.member_id=q.member_id;

-- 按创建时间、流水ID从新到旧分配可用余额。只对旧退回计算其前面的入账，
-- 未用完的退回整条保留；其占用的余额从本次应过期的旧积分中扣除。
INSERT INTO exp_refunds
SELECT r.points_log_id AS id,r.member_id,
       LEAST(r.points_change,GREATEST(0,b.old_balance-COALESCE(SUM(n.points_change),0))) AS retained
FROM exp_book b JOIN points_log_3 r ON r.member_id=b.member_id
  AND r.business_id=10 AND r.sharding_value=3 AND r.deleted=0 AND r.points_type=6
  AND r.points_change>0 AND r.create_time<@expiry_cutoff
LEFT JOIN points_log_3 n ON n.member_id=r.member_id AND n.business_id=10 AND n.sharding_value=3 AND n.deleted=0
  AND n.create_time<@expiry_cutoff AND (n.create_time>r.create_time OR (n.create_time=r.create_time AND n.points_log_id>r.points_log_id))
  AND (n.points_type=6 OR (n.points_type=1 AND n.expire_settled_at IS NULL))
WHERE b.bad=0 AND b.old_balance>0 AND b.available BETWEEN 0 AND 2147483647
  AND b.available<=b.open_credit AND b.available+b.frozen<=9223372036854775807
GROUP BY r.points_log_id,r.member_id,r.points_change,b.old_balance;

INSERT INTO exp_move
SELECT p.points_log_id AS id,p.member_id,p.points_type AS k,p.points_change AS amount,
       p.points_log_status AS st,p.create_time AS t,p.expire_settled_at AS settled
FROM exp_book b JOIN points_log_3 p ON p.member_id=b.member_id
  AND p.business_id=10 AND p.sharding_value=3 AND p.deleted=0
LEFT JOIN exp_refunds r ON r.id=p.points_log_id
WHERE p.create_time<@expiry_cutoff AND p.points_type IN (1,2,3,5,6) AND COALESCE(r.retained,0)=0
  AND b.bad=0 AND b.available BETWEEN 0 AND 2147483647 AND b.available<=b.open_credit
  AND b.available+b.frozen<=9223372036854775807;

INSERT INTO exp_plan
SELECT x.*, b.old_balance-COALESCE(r.retained,0) AS expiry
FROM (
    SELECT member_id,COUNT(*) AS cnt,SUM(amount) AS net,SUM(IF(st<>3,amount,0)) AS display_net,
           SUM(IF(k=1,amount,0)) AS earned,-SUM(IF(k IN (2,5),amount,0)) AS spent,
           -SUM(IF(k=3,amount,0)) AS legacy_expired,SUM(IF(k=6,amount,0)) AS refunded,
           MIN(t) AS first_time,MAX(t) AS last_time
    FROM exp_move GROUP BY member_id
) x JOIN exp_book b ON b.member_id=x.member_id
LEFT JOIN (SELECT member_id,SUM(retained) AS retained FROM exp_refunds GROUP BY member_id) r ON r.member_id=x.member_id;

-- 3. 整表集合更新：修正可用和冻结余额，扣此次过期，累计积分最低为零。
UPDATE wx_member_3 m JOIN exp_plan x ON x.member_id=m.member_id
JOIN exp_book b ON b.member_id=m.member_id
SET m.member_integral=b.available-x.expiry, m.freeze_points=b.frozen,
    m.integral_frozen=IF(x.expiry=0,m.integral_frozen,GREATEST(0,CAST(m.integral_frozen AS DECIMAL(65,0))-x.expiry)),
    m.update_time=NOW()
WHERE m.business_id=10 AND m.sharding_value=3 AND m.deleted=0
  AND (x.expiry>0 OR m.member_integral<>b.available OR NOT(m.freeze_points<=>b.frozen));

INSERT INTO points_log_archive_3
    (business_id,member_id,shard_no,archived_count,earned_points,spent_points,expired_points,
     refund_points,other_net_points,net_points,display_net_points,expired_without_log_points,first_source_time,last_source_time)
SELECT 10,x.member_id,3,x.cnt,x.earned,x.spent,x.legacy_expired,x.refunded,0,x.net,x.display_net,x.expiry,x.first_time,x.last_time
FROM exp_plan x WHERE TRUE
ON DUPLICATE KEY UPDATE
    first_source_time=IF(archived_count=0,VALUES(first_source_time),LEAST(first_source_time,VALUES(first_source_time))),
    last_source_time=IF(archived_count=0,VALUES(last_source_time),GREATEST(last_source_time,VALUES(last_source_time))),
    archived_count=archived_count+VALUES(archived_count),earned_points=earned_points+VALUES(earned_points),
    spent_points=spent_points+VALUES(spent_points),expired_points=expired_points+VALUES(expired_points),
    refund_points=refund_points+VALUES(refund_points),net_points=net_points+VALUES(net_points),
    display_net_points=display_net_points+VALUES(display_net_points),
    expired_without_log_points=expired_without_log_points+VALUES(expired_without_log_points);

DELETE p FROM exp_move x STRAIGHT_JOIN points_log_3 p ON p.points_log_id=x.id
WHERE p.business_id=10 AND p.sharding_value=3 AND p.deleted=0 AND p.member_id=x.member_id
  AND p.points_type=x.k AND p.points_change=x.amount AND p.create_time=x.t AND p.create_time<@expiry_cutoff
  AND p.points_log_status<=>x.st AND p.expire_settled_at<=>x.settled;
SET @removed=ROW_COUNT();

-- 4. 从物理表重新对账，整段核对成功才提交。异常账本和找不到的会员没有进入写入计划。
INSERT INTO exp_after
SELECT x.member_id,COALESCE(SUM(IF(p.points_type<>4,p.points_change,0)),0) AS live,
       COALESCE(SUM(IF(p.points_type=4,p.points_change,0)),0) AS frozen
FROM exp_plan x LEFT JOIN points_log_3 p ON p.business_id=10 AND p.sharding_value=3 AND p.deleted=0 AND p.member_id=x.member_id
GROUP BY x.member_id;
SELECT COUNT(*) INTO @mismatches FROM exp_plan x JOIN exp_book b ON b.member_id=x.member_id
JOIN exp_accounts orig ON orig.member_id=x.member_id JOIN exp_after t ON t.member_id=x.member_id
LEFT JOIN wx_member_3 m ON m.member_id=x.member_id AND m.business_id=10 AND m.sharding_value=3 AND m.deleted=0
LEFT JOIN points_log_archive_3 a ON a.business_id=10 AND a.member_id=x.member_id
WHERE a.member_id IS NULL OR m.member_id IS NULL OR a.archived_count<>b.old_count+x.cnt
   OR a.net_points-a.expired_without_log_points<>b.carry+x.net-x.expiry
   OR m.member_integral<>b.available-x.expiry OR m.member_integral<>t.live+a.net_points-a.expired_without_log_points
   OR NOT(m.freeze_points<=>b.frozen) OR t.frozen<>b.frozen
   OR NOT(m.integral_frozen<=>IF(x.expiry=0,orig.integral_frozen,GREATEST(0,CAST(orig.integral_frozen AS DECIMAL(65,0))-x.expiry)));
SELECT COUNT(*),COALESCE(SUM(cnt),0),COALESCE(SUM(expiry),0) INTO @handled,@planned,@expired FROM exp_plan;
SELECT COUNT(*) INTO @bad_books FROM exp_book WHERE bad>0 OR available NOT BETWEEN 0 AND 2147483647
  OR available>open_credit OR available+frozen>9223372036854775807;
SELECT (SELECT COUNT(*) FROM exp_members)-(SELECT COUNT(*) FROM exp_accounts) INTO @missing;
SET @finish=IF(@mismatches=0 AND @removed=@planned,'COMMIT','ROLLBACK');
PREPARE expiry_finish FROM @finish;
EXECUTE expiry_finish;
DEALLOCATE PREPARE expiry_finish;
SELECT 3 AS 分表,@expiry_cutoff AS 截止时间,@finish AS 事务结果,@mismatches AS 对账异常人数,
       @bad_books AS 跳过异常账本人数,@missing AS 缺少会员人数,
       IF(@finish='COMMIT',@handled,0) AS 实际处理会员,IF(@finish='COMMIT',@removed,0) AS 实际归档条数,
       IF(@finish='COMMIT',@expired,0) AS 实际过期积分;
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;

-- ==================== 4 号分表 ====================
-- 1. 找出有旧流水的会员。临时表仅存在于当前连接，单段可独立执行。
SET @expiry_cutoff = COALESCE(@expiry_cutoff, DATE_FORMAT(UTC_TIMESTAMP() + INTERVAL 8 HOUR - INTERVAL 27 DAY, '%Y-%m-28') - INTERVAL 1 YEAR);
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;
CREATE TEMPORARY TABLE exp_members (member_id BIGINT PRIMARY KEY) ENGINE=InnoDB;
INSERT INTO exp_members
SELECT DISTINCT member_id FROM points_log_4
WHERE business_id=10 AND sharding_value=4 AND deleted=0 AND create_time<@expiry_cutoff
  AND points_type IN (1,2,3,5,6) AND member_id>0 AND MOD(member_id,10)=4;

CREATE TEMPORARY TABLE exp_accounts (
    member_id BIGINT PRIMARY KEY, member_integral INT, integral_frozen BIGINT, freeze_points BIGINT
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_book (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0), open_credit DECIMAL(65,0), recent_credit DECIMAL(65,0), bad BIGINT, old_count BIGINT, carry DECIMAL(65,0), available DECIMAL(65,0), old_balance DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_refunds (
    id BIGINT PRIMARY KEY, member_id BIGINT, retained DECIMAL(65,0), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_move (
    id BIGINT PRIMARY KEY, member_id BIGINT, k INT, amount BIGINT, st INT, t DATETIME(6), settled DATETIME(6), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_plan (
    member_id BIGINT PRIMARY KEY, cnt BIGINT, net DECIMAL(65,0), display_net DECIMAL(65,0), earned DECIMAL(65,0), spent DECIMAL(65,0), legacy_expired DECIMAL(65,0), refunded DECIMAL(65,0), first_time DATETIME(6), last_time DATETIME(6), expiry DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_after (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0)
) ENGINE=InnoDB;

SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
INSERT INTO exp_accounts
SELECT m.member_id, m.member_integral, m.integral_frozen, m.freeze_points
FROM exp_members c STRAIGHT_JOIN wx_member_4 m ON m.member_id=c.member_id
WHERE m.business_id=10 AND m.sharding_value=4 AND m.deleted=0
ORDER BY m.member_id FOR UPDATE;

-- 2. 同一会员一次汇总完整在线账本。可用含历史结转，冻结单独核对。
INSERT INTO exp_book
SELECT q.*, COALESCE(a.archived_count,0) AS old_count,
       COALESCE(a.net_points-a.expired_without_log_points,0) AS carry,
       q.live+COALESCE(a.net_points-a.expired_without_log_points,0) AS available,
       GREATEST(0,q.live+COALESCE(a.net_points-a.expired_without_log_points,0)-q.recent_credit) AS old_balance
FROM (
    SELECT p.member_id,
           SUM(IF(p.points_type<>4,p.points_change,0)) AS live,
           SUM(IF(p.points_type=4,p.points_change,0)) AS frozen,
           SUM(IF((p.points_type=1 AND p.expire_settled_at IS NULL) OR p.points_type=6,p.points_change,0)) AS open_credit,
           SUM(IF(p.create_time>=@expiry_cutoff AND ((p.points_type=1 AND p.expire_settled_at IS NULL)
                  OR p.points_type=6),p.points_change,0)) AS recent_credit,
           SUM(p.points_change IS NULL OR p.points_type IS NULL OR p.points_type NOT IN (1,2,3,4,5,6)
               OR (p.points_type<>4 AND p.create_time IS NULL) OR (p.points_type IN (1,4,6) AND p.points_change<0)
               OR (p.points_type IN (2,5) AND p.points_change>0) OR (p.points_type=3 AND p.points_change>=0)) AS bad
    FROM exp_accounts m STRAIGHT_JOIN points_log_4 p
      ON p.business_id=10 AND p.sharding_value=4 AND p.member_id=m.member_id AND p.deleted=0
    GROUP BY p.member_id
) q LEFT JOIN points_log_archive_4 a ON a.business_id=10 AND a.member_id=q.member_id;

-- 按创建时间、流水ID从新到旧分配可用余额。只对旧退回计算其前面的入账，
-- 未用完的退回整条保留；其占用的余额从本次应过期的旧积分中扣除。
INSERT INTO exp_refunds
SELECT r.points_log_id AS id,r.member_id,
       LEAST(r.points_change,GREATEST(0,b.old_balance-COALESCE(SUM(n.points_change),0))) AS retained
FROM exp_book b JOIN points_log_4 r ON r.member_id=b.member_id
  AND r.business_id=10 AND r.sharding_value=4 AND r.deleted=0 AND r.points_type=6
  AND r.points_change>0 AND r.create_time<@expiry_cutoff
LEFT JOIN points_log_4 n ON n.member_id=r.member_id AND n.business_id=10 AND n.sharding_value=4 AND n.deleted=0
  AND n.create_time<@expiry_cutoff AND (n.create_time>r.create_time OR (n.create_time=r.create_time AND n.points_log_id>r.points_log_id))
  AND (n.points_type=6 OR (n.points_type=1 AND n.expire_settled_at IS NULL))
WHERE b.bad=0 AND b.old_balance>0 AND b.available BETWEEN 0 AND 2147483647
  AND b.available<=b.open_credit AND b.available+b.frozen<=9223372036854775807
GROUP BY r.points_log_id,r.member_id,r.points_change,b.old_balance;

INSERT INTO exp_move
SELECT p.points_log_id AS id,p.member_id,p.points_type AS k,p.points_change AS amount,
       p.points_log_status AS st,p.create_time AS t,p.expire_settled_at AS settled
FROM exp_book b JOIN points_log_4 p ON p.member_id=b.member_id
  AND p.business_id=10 AND p.sharding_value=4 AND p.deleted=0
LEFT JOIN exp_refunds r ON r.id=p.points_log_id
WHERE p.create_time<@expiry_cutoff AND p.points_type IN (1,2,3,5,6) AND COALESCE(r.retained,0)=0
  AND b.bad=0 AND b.available BETWEEN 0 AND 2147483647 AND b.available<=b.open_credit
  AND b.available+b.frozen<=9223372036854775807;

INSERT INTO exp_plan
SELECT x.*, b.old_balance-COALESCE(r.retained,0) AS expiry
FROM (
    SELECT member_id,COUNT(*) AS cnt,SUM(amount) AS net,SUM(IF(st<>3,amount,0)) AS display_net,
           SUM(IF(k=1,amount,0)) AS earned,-SUM(IF(k IN (2,5),amount,0)) AS spent,
           -SUM(IF(k=3,amount,0)) AS legacy_expired,SUM(IF(k=6,amount,0)) AS refunded,
           MIN(t) AS first_time,MAX(t) AS last_time
    FROM exp_move GROUP BY member_id
) x JOIN exp_book b ON b.member_id=x.member_id
LEFT JOIN (SELECT member_id,SUM(retained) AS retained FROM exp_refunds GROUP BY member_id) r ON r.member_id=x.member_id;

-- 3. 整表集合更新：修正可用和冻结余额，扣此次过期，累计积分最低为零。
UPDATE wx_member_4 m JOIN exp_plan x ON x.member_id=m.member_id
JOIN exp_book b ON b.member_id=m.member_id
SET m.member_integral=b.available-x.expiry, m.freeze_points=b.frozen,
    m.integral_frozen=IF(x.expiry=0,m.integral_frozen,GREATEST(0,CAST(m.integral_frozen AS DECIMAL(65,0))-x.expiry)),
    m.update_time=NOW()
WHERE m.business_id=10 AND m.sharding_value=4 AND m.deleted=0
  AND (x.expiry>0 OR m.member_integral<>b.available OR NOT(m.freeze_points<=>b.frozen));

INSERT INTO points_log_archive_4
    (business_id,member_id,shard_no,archived_count,earned_points,spent_points,expired_points,
     refund_points,other_net_points,net_points,display_net_points,expired_without_log_points,first_source_time,last_source_time)
SELECT 10,x.member_id,4,x.cnt,x.earned,x.spent,x.legacy_expired,x.refunded,0,x.net,x.display_net,x.expiry,x.first_time,x.last_time
FROM exp_plan x WHERE TRUE
ON DUPLICATE KEY UPDATE
    first_source_time=IF(archived_count=0,VALUES(first_source_time),LEAST(first_source_time,VALUES(first_source_time))),
    last_source_time=IF(archived_count=0,VALUES(last_source_time),GREATEST(last_source_time,VALUES(last_source_time))),
    archived_count=archived_count+VALUES(archived_count),earned_points=earned_points+VALUES(earned_points),
    spent_points=spent_points+VALUES(spent_points),expired_points=expired_points+VALUES(expired_points),
    refund_points=refund_points+VALUES(refund_points),net_points=net_points+VALUES(net_points),
    display_net_points=display_net_points+VALUES(display_net_points),
    expired_without_log_points=expired_without_log_points+VALUES(expired_without_log_points);

DELETE p FROM exp_move x STRAIGHT_JOIN points_log_4 p ON p.points_log_id=x.id
WHERE p.business_id=10 AND p.sharding_value=4 AND p.deleted=0 AND p.member_id=x.member_id
  AND p.points_type=x.k AND p.points_change=x.amount AND p.create_time=x.t AND p.create_time<@expiry_cutoff
  AND p.points_log_status<=>x.st AND p.expire_settled_at<=>x.settled;
SET @removed=ROW_COUNT();

-- 4. 从物理表重新对账，整段核对成功才提交。异常账本和找不到的会员没有进入写入计划。
INSERT INTO exp_after
SELECT x.member_id,COALESCE(SUM(IF(p.points_type<>4,p.points_change,0)),0) AS live,
       COALESCE(SUM(IF(p.points_type=4,p.points_change,0)),0) AS frozen
FROM exp_plan x LEFT JOIN points_log_4 p ON p.business_id=10 AND p.sharding_value=4 AND p.deleted=0 AND p.member_id=x.member_id
GROUP BY x.member_id;
SELECT COUNT(*) INTO @mismatches FROM exp_plan x JOIN exp_book b ON b.member_id=x.member_id
JOIN exp_accounts orig ON orig.member_id=x.member_id JOIN exp_after t ON t.member_id=x.member_id
LEFT JOIN wx_member_4 m ON m.member_id=x.member_id AND m.business_id=10 AND m.sharding_value=4 AND m.deleted=0
LEFT JOIN points_log_archive_4 a ON a.business_id=10 AND a.member_id=x.member_id
WHERE a.member_id IS NULL OR m.member_id IS NULL OR a.archived_count<>b.old_count+x.cnt
   OR a.net_points-a.expired_without_log_points<>b.carry+x.net-x.expiry
   OR m.member_integral<>b.available-x.expiry OR m.member_integral<>t.live+a.net_points-a.expired_without_log_points
   OR NOT(m.freeze_points<=>b.frozen) OR t.frozen<>b.frozen
   OR NOT(m.integral_frozen<=>IF(x.expiry=0,orig.integral_frozen,GREATEST(0,CAST(orig.integral_frozen AS DECIMAL(65,0))-x.expiry)));
SELECT COUNT(*),COALESCE(SUM(cnt),0),COALESCE(SUM(expiry),0) INTO @handled,@planned,@expired FROM exp_plan;
SELECT COUNT(*) INTO @bad_books FROM exp_book WHERE bad>0 OR available NOT BETWEEN 0 AND 2147483647
  OR available>open_credit OR available+frozen>9223372036854775807;
SELECT (SELECT COUNT(*) FROM exp_members)-(SELECT COUNT(*) FROM exp_accounts) INTO @missing;
SET @finish=IF(@mismatches=0 AND @removed=@planned,'COMMIT','ROLLBACK');
PREPARE expiry_finish FROM @finish;
EXECUTE expiry_finish;
DEALLOCATE PREPARE expiry_finish;
SELECT 4 AS 分表,@expiry_cutoff AS 截止时间,@finish AS 事务结果,@mismatches AS 对账异常人数,
       @bad_books AS 跳过异常账本人数,@missing AS 缺少会员人数,
       IF(@finish='COMMIT',@handled,0) AS 实际处理会员,IF(@finish='COMMIT',@removed,0) AS 实际归档条数,
       IF(@finish='COMMIT',@expired,0) AS 实际过期积分;
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;

-- ==================== 5 号分表 ====================
-- 1. 找出有旧流水的会员。临时表仅存在于当前连接，单段可独立执行。
SET @expiry_cutoff = COALESCE(@expiry_cutoff, DATE_FORMAT(UTC_TIMESTAMP() + INTERVAL 8 HOUR - INTERVAL 27 DAY, '%Y-%m-28') - INTERVAL 1 YEAR);
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;
CREATE TEMPORARY TABLE exp_members (member_id BIGINT PRIMARY KEY) ENGINE=InnoDB;
INSERT INTO exp_members
SELECT DISTINCT member_id FROM points_log_5
WHERE business_id=10 AND sharding_value=5 AND deleted=0 AND create_time<@expiry_cutoff
  AND points_type IN (1,2,3,5,6) AND member_id>0 AND MOD(member_id,10)=5;

CREATE TEMPORARY TABLE exp_accounts (
    member_id BIGINT PRIMARY KEY, member_integral INT, integral_frozen BIGINT, freeze_points BIGINT
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_book (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0), open_credit DECIMAL(65,0), recent_credit DECIMAL(65,0), bad BIGINT, old_count BIGINT, carry DECIMAL(65,0), available DECIMAL(65,0), old_balance DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_refunds (
    id BIGINT PRIMARY KEY, member_id BIGINT, retained DECIMAL(65,0), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_move (
    id BIGINT PRIMARY KEY, member_id BIGINT, k INT, amount BIGINT, st INT, t DATETIME(6), settled DATETIME(6), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_plan (
    member_id BIGINT PRIMARY KEY, cnt BIGINT, net DECIMAL(65,0), display_net DECIMAL(65,0), earned DECIMAL(65,0), spent DECIMAL(65,0), legacy_expired DECIMAL(65,0), refunded DECIMAL(65,0), first_time DATETIME(6), last_time DATETIME(6), expiry DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_after (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0)
) ENGINE=InnoDB;

SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
INSERT INTO exp_accounts
SELECT m.member_id, m.member_integral, m.integral_frozen, m.freeze_points
FROM exp_members c STRAIGHT_JOIN wx_member_5 m ON m.member_id=c.member_id
WHERE m.business_id=10 AND m.sharding_value=5 AND m.deleted=0
ORDER BY m.member_id FOR UPDATE;

-- 2. 同一会员一次汇总完整在线账本。可用含历史结转，冻结单独核对。
INSERT INTO exp_book
SELECT q.*, COALESCE(a.archived_count,0) AS old_count,
       COALESCE(a.net_points-a.expired_without_log_points,0) AS carry,
       q.live+COALESCE(a.net_points-a.expired_without_log_points,0) AS available,
       GREATEST(0,q.live+COALESCE(a.net_points-a.expired_without_log_points,0)-q.recent_credit) AS old_balance
FROM (
    SELECT p.member_id,
           SUM(IF(p.points_type<>4,p.points_change,0)) AS live,
           SUM(IF(p.points_type=4,p.points_change,0)) AS frozen,
           SUM(IF((p.points_type=1 AND p.expire_settled_at IS NULL) OR p.points_type=6,p.points_change,0)) AS open_credit,
           SUM(IF(p.create_time>=@expiry_cutoff AND ((p.points_type=1 AND p.expire_settled_at IS NULL)
                  OR p.points_type=6),p.points_change,0)) AS recent_credit,
           SUM(p.points_change IS NULL OR p.points_type IS NULL OR p.points_type NOT IN (1,2,3,4,5,6)
               OR (p.points_type<>4 AND p.create_time IS NULL) OR (p.points_type IN (1,4,6) AND p.points_change<0)
               OR (p.points_type IN (2,5) AND p.points_change>0) OR (p.points_type=3 AND p.points_change>=0)) AS bad
    FROM exp_accounts m STRAIGHT_JOIN points_log_5 p
      ON p.business_id=10 AND p.sharding_value=5 AND p.member_id=m.member_id AND p.deleted=0
    GROUP BY p.member_id
) q LEFT JOIN points_log_archive_5 a ON a.business_id=10 AND a.member_id=q.member_id;

-- 按创建时间、流水ID从新到旧分配可用余额。只对旧退回计算其前面的入账，
-- 未用完的退回整条保留；其占用的余额从本次应过期的旧积分中扣除。
INSERT INTO exp_refunds
SELECT r.points_log_id AS id,r.member_id,
       LEAST(r.points_change,GREATEST(0,b.old_balance-COALESCE(SUM(n.points_change),0))) AS retained
FROM exp_book b JOIN points_log_5 r ON r.member_id=b.member_id
  AND r.business_id=10 AND r.sharding_value=5 AND r.deleted=0 AND r.points_type=6
  AND r.points_change>0 AND r.create_time<@expiry_cutoff
LEFT JOIN points_log_5 n ON n.member_id=r.member_id AND n.business_id=10 AND n.sharding_value=5 AND n.deleted=0
  AND n.create_time<@expiry_cutoff AND (n.create_time>r.create_time OR (n.create_time=r.create_time AND n.points_log_id>r.points_log_id))
  AND (n.points_type=6 OR (n.points_type=1 AND n.expire_settled_at IS NULL))
WHERE b.bad=0 AND b.old_balance>0 AND b.available BETWEEN 0 AND 2147483647
  AND b.available<=b.open_credit AND b.available+b.frozen<=9223372036854775807
GROUP BY r.points_log_id,r.member_id,r.points_change,b.old_balance;

INSERT INTO exp_move
SELECT p.points_log_id AS id,p.member_id,p.points_type AS k,p.points_change AS amount,
       p.points_log_status AS st,p.create_time AS t,p.expire_settled_at AS settled
FROM exp_book b JOIN points_log_5 p ON p.member_id=b.member_id
  AND p.business_id=10 AND p.sharding_value=5 AND p.deleted=0
LEFT JOIN exp_refunds r ON r.id=p.points_log_id
WHERE p.create_time<@expiry_cutoff AND p.points_type IN (1,2,3,5,6) AND COALESCE(r.retained,0)=0
  AND b.bad=0 AND b.available BETWEEN 0 AND 2147483647 AND b.available<=b.open_credit
  AND b.available+b.frozen<=9223372036854775807;

INSERT INTO exp_plan
SELECT x.*, b.old_balance-COALESCE(r.retained,0) AS expiry
FROM (
    SELECT member_id,COUNT(*) AS cnt,SUM(amount) AS net,SUM(IF(st<>3,amount,0)) AS display_net,
           SUM(IF(k=1,amount,0)) AS earned,-SUM(IF(k IN (2,5),amount,0)) AS spent,
           -SUM(IF(k=3,amount,0)) AS legacy_expired,SUM(IF(k=6,amount,0)) AS refunded,
           MIN(t) AS first_time,MAX(t) AS last_time
    FROM exp_move GROUP BY member_id
) x JOIN exp_book b ON b.member_id=x.member_id
LEFT JOIN (SELECT member_id,SUM(retained) AS retained FROM exp_refunds GROUP BY member_id) r ON r.member_id=x.member_id;

-- 3. 整表集合更新：修正可用和冻结余额，扣此次过期，累计积分最低为零。
UPDATE wx_member_5 m JOIN exp_plan x ON x.member_id=m.member_id
JOIN exp_book b ON b.member_id=m.member_id
SET m.member_integral=b.available-x.expiry, m.freeze_points=b.frozen,
    m.integral_frozen=IF(x.expiry=0,m.integral_frozen,GREATEST(0,CAST(m.integral_frozen AS DECIMAL(65,0))-x.expiry)),
    m.update_time=NOW()
WHERE m.business_id=10 AND m.sharding_value=5 AND m.deleted=0
  AND (x.expiry>0 OR m.member_integral<>b.available OR NOT(m.freeze_points<=>b.frozen));

INSERT INTO points_log_archive_5
    (business_id,member_id,shard_no,archived_count,earned_points,spent_points,expired_points,
     refund_points,other_net_points,net_points,display_net_points,expired_without_log_points,first_source_time,last_source_time)
SELECT 10,x.member_id,5,x.cnt,x.earned,x.spent,x.legacy_expired,x.refunded,0,x.net,x.display_net,x.expiry,x.first_time,x.last_time
FROM exp_plan x WHERE TRUE
ON DUPLICATE KEY UPDATE
    first_source_time=IF(archived_count=0,VALUES(first_source_time),LEAST(first_source_time,VALUES(first_source_time))),
    last_source_time=IF(archived_count=0,VALUES(last_source_time),GREATEST(last_source_time,VALUES(last_source_time))),
    archived_count=archived_count+VALUES(archived_count),earned_points=earned_points+VALUES(earned_points),
    spent_points=spent_points+VALUES(spent_points),expired_points=expired_points+VALUES(expired_points),
    refund_points=refund_points+VALUES(refund_points),net_points=net_points+VALUES(net_points),
    display_net_points=display_net_points+VALUES(display_net_points),
    expired_without_log_points=expired_without_log_points+VALUES(expired_without_log_points);

DELETE p FROM exp_move x STRAIGHT_JOIN points_log_5 p ON p.points_log_id=x.id
WHERE p.business_id=10 AND p.sharding_value=5 AND p.deleted=0 AND p.member_id=x.member_id
  AND p.points_type=x.k AND p.points_change=x.amount AND p.create_time=x.t AND p.create_time<@expiry_cutoff
  AND p.points_log_status<=>x.st AND p.expire_settled_at<=>x.settled;
SET @removed=ROW_COUNT();

-- 4. 从物理表重新对账，整段核对成功才提交。异常账本和找不到的会员没有进入写入计划。
INSERT INTO exp_after
SELECT x.member_id,COALESCE(SUM(IF(p.points_type<>4,p.points_change,0)),0) AS live,
       COALESCE(SUM(IF(p.points_type=4,p.points_change,0)),0) AS frozen
FROM exp_plan x LEFT JOIN points_log_5 p ON p.business_id=10 AND p.sharding_value=5 AND p.deleted=0 AND p.member_id=x.member_id
GROUP BY x.member_id;
SELECT COUNT(*) INTO @mismatches FROM exp_plan x JOIN exp_book b ON b.member_id=x.member_id
JOIN exp_accounts orig ON orig.member_id=x.member_id JOIN exp_after t ON t.member_id=x.member_id
LEFT JOIN wx_member_5 m ON m.member_id=x.member_id AND m.business_id=10 AND m.sharding_value=5 AND m.deleted=0
LEFT JOIN points_log_archive_5 a ON a.business_id=10 AND a.member_id=x.member_id
WHERE a.member_id IS NULL OR m.member_id IS NULL OR a.archived_count<>b.old_count+x.cnt
   OR a.net_points-a.expired_without_log_points<>b.carry+x.net-x.expiry
   OR m.member_integral<>b.available-x.expiry OR m.member_integral<>t.live+a.net_points-a.expired_without_log_points
   OR NOT(m.freeze_points<=>b.frozen) OR t.frozen<>b.frozen
   OR NOT(m.integral_frozen<=>IF(x.expiry=0,orig.integral_frozen,GREATEST(0,CAST(orig.integral_frozen AS DECIMAL(65,0))-x.expiry)));
SELECT COUNT(*),COALESCE(SUM(cnt),0),COALESCE(SUM(expiry),0) INTO @handled,@planned,@expired FROM exp_plan;
SELECT COUNT(*) INTO @bad_books FROM exp_book WHERE bad>0 OR available NOT BETWEEN 0 AND 2147483647
  OR available>open_credit OR available+frozen>9223372036854775807;
SELECT (SELECT COUNT(*) FROM exp_members)-(SELECT COUNT(*) FROM exp_accounts) INTO @missing;
SET @finish=IF(@mismatches=0 AND @removed=@planned,'COMMIT','ROLLBACK');
PREPARE expiry_finish FROM @finish;
EXECUTE expiry_finish;
DEALLOCATE PREPARE expiry_finish;
SELECT 5 AS 分表,@expiry_cutoff AS 截止时间,@finish AS 事务结果,@mismatches AS 对账异常人数,
       @bad_books AS 跳过异常账本人数,@missing AS 缺少会员人数,
       IF(@finish='COMMIT',@handled,0) AS 实际处理会员,IF(@finish='COMMIT',@removed,0) AS 实际归档条数,
       IF(@finish='COMMIT',@expired,0) AS 实际过期积分;
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;

-- ==================== 6 号分表 ====================
-- 1. 找出有旧流水的会员。临时表仅存在于当前连接，单段可独立执行。
SET @expiry_cutoff = COALESCE(@expiry_cutoff, DATE_FORMAT(UTC_TIMESTAMP() + INTERVAL 8 HOUR - INTERVAL 27 DAY, '%Y-%m-28') - INTERVAL 1 YEAR);
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;
CREATE TEMPORARY TABLE exp_members (member_id BIGINT PRIMARY KEY) ENGINE=InnoDB;
INSERT INTO exp_members
SELECT DISTINCT member_id FROM points_log_6
WHERE business_id=10 AND sharding_value=6 AND deleted=0 AND create_time<@expiry_cutoff
  AND points_type IN (1,2,3,5,6) AND member_id>0 AND MOD(member_id,10)=6;

CREATE TEMPORARY TABLE exp_accounts (
    member_id BIGINT PRIMARY KEY, member_integral INT, integral_frozen BIGINT, freeze_points BIGINT
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_book (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0), open_credit DECIMAL(65,0), recent_credit DECIMAL(65,0), bad BIGINT, old_count BIGINT, carry DECIMAL(65,0), available DECIMAL(65,0), old_balance DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_refunds (
    id BIGINT PRIMARY KEY, member_id BIGINT, retained DECIMAL(65,0), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_move (
    id BIGINT PRIMARY KEY, member_id BIGINT, k INT, amount BIGINT, st INT, t DATETIME(6), settled DATETIME(6), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_plan (
    member_id BIGINT PRIMARY KEY, cnt BIGINT, net DECIMAL(65,0), display_net DECIMAL(65,0), earned DECIMAL(65,0), spent DECIMAL(65,0), legacy_expired DECIMAL(65,0), refunded DECIMAL(65,0), first_time DATETIME(6), last_time DATETIME(6), expiry DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_after (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0)
) ENGINE=InnoDB;

SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
INSERT INTO exp_accounts
SELECT m.member_id, m.member_integral, m.integral_frozen, m.freeze_points
FROM exp_members c STRAIGHT_JOIN wx_member_6 m ON m.member_id=c.member_id
WHERE m.business_id=10 AND m.sharding_value=6 AND m.deleted=0
ORDER BY m.member_id FOR UPDATE;

-- 2. 同一会员一次汇总完整在线账本。可用含历史结转，冻结单独核对。
INSERT INTO exp_book
SELECT q.*, COALESCE(a.archived_count,0) AS old_count,
       COALESCE(a.net_points-a.expired_without_log_points,0) AS carry,
       q.live+COALESCE(a.net_points-a.expired_without_log_points,0) AS available,
       GREATEST(0,q.live+COALESCE(a.net_points-a.expired_without_log_points,0)-q.recent_credit) AS old_balance
FROM (
    SELECT p.member_id,
           SUM(IF(p.points_type<>4,p.points_change,0)) AS live,
           SUM(IF(p.points_type=4,p.points_change,0)) AS frozen,
           SUM(IF((p.points_type=1 AND p.expire_settled_at IS NULL) OR p.points_type=6,p.points_change,0)) AS open_credit,
           SUM(IF(p.create_time>=@expiry_cutoff AND ((p.points_type=1 AND p.expire_settled_at IS NULL)
                  OR p.points_type=6),p.points_change,0)) AS recent_credit,
           SUM(p.points_change IS NULL OR p.points_type IS NULL OR p.points_type NOT IN (1,2,3,4,5,6)
               OR (p.points_type<>4 AND p.create_time IS NULL) OR (p.points_type IN (1,4,6) AND p.points_change<0)
               OR (p.points_type IN (2,5) AND p.points_change>0) OR (p.points_type=3 AND p.points_change>=0)) AS bad
    FROM exp_accounts m STRAIGHT_JOIN points_log_6 p
      ON p.business_id=10 AND p.sharding_value=6 AND p.member_id=m.member_id AND p.deleted=0
    GROUP BY p.member_id
) q LEFT JOIN points_log_archive_6 a ON a.business_id=10 AND a.member_id=q.member_id;

-- 按创建时间、流水ID从新到旧分配可用余额。只对旧退回计算其前面的入账，
-- 未用完的退回整条保留；其占用的余额从本次应过期的旧积分中扣除。
INSERT INTO exp_refunds
SELECT r.points_log_id AS id,r.member_id,
       LEAST(r.points_change,GREATEST(0,b.old_balance-COALESCE(SUM(n.points_change),0))) AS retained
FROM exp_book b JOIN points_log_6 r ON r.member_id=b.member_id
  AND r.business_id=10 AND r.sharding_value=6 AND r.deleted=0 AND r.points_type=6
  AND r.points_change>0 AND r.create_time<@expiry_cutoff
LEFT JOIN points_log_6 n ON n.member_id=r.member_id AND n.business_id=10 AND n.sharding_value=6 AND n.deleted=0
  AND n.create_time<@expiry_cutoff AND (n.create_time>r.create_time OR (n.create_time=r.create_time AND n.points_log_id>r.points_log_id))
  AND (n.points_type=6 OR (n.points_type=1 AND n.expire_settled_at IS NULL))
WHERE b.bad=0 AND b.old_balance>0 AND b.available BETWEEN 0 AND 2147483647
  AND b.available<=b.open_credit AND b.available+b.frozen<=9223372036854775807
GROUP BY r.points_log_id,r.member_id,r.points_change,b.old_balance;

INSERT INTO exp_move
SELECT p.points_log_id AS id,p.member_id,p.points_type AS k,p.points_change AS amount,
       p.points_log_status AS st,p.create_time AS t,p.expire_settled_at AS settled
FROM exp_book b JOIN points_log_6 p ON p.member_id=b.member_id
  AND p.business_id=10 AND p.sharding_value=6 AND p.deleted=0
LEFT JOIN exp_refunds r ON r.id=p.points_log_id
WHERE p.create_time<@expiry_cutoff AND p.points_type IN (1,2,3,5,6) AND COALESCE(r.retained,0)=0
  AND b.bad=0 AND b.available BETWEEN 0 AND 2147483647 AND b.available<=b.open_credit
  AND b.available+b.frozen<=9223372036854775807;

INSERT INTO exp_plan
SELECT x.*, b.old_balance-COALESCE(r.retained,0) AS expiry
FROM (
    SELECT member_id,COUNT(*) AS cnt,SUM(amount) AS net,SUM(IF(st<>3,amount,0)) AS display_net,
           SUM(IF(k=1,amount,0)) AS earned,-SUM(IF(k IN (2,5),amount,0)) AS spent,
           -SUM(IF(k=3,amount,0)) AS legacy_expired,SUM(IF(k=6,amount,0)) AS refunded,
           MIN(t) AS first_time,MAX(t) AS last_time
    FROM exp_move GROUP BY member_id
) x JOIN exp_book b ON b.member_id=x.member_id
LEFT JOIN (SELECT member_id,SUM(retained) AS retained FROM exp_refunds GROUP BY member_id) r ON r.member_id=x.member_id;

-- 3. 整表集合更新：修正可用和冻结余额，扣此次过期，累计积分最低为零。
UPDATE wx_member_6 m JOIN exp_plan x ON x.member_id=m.member_id
JOIN exp_book b ON b.member_id=m.member_id
SET m.member_integral=b.available-x.expiry, m.freeze_points=b.frozen,
    m.integral_frozen=IF(x.expiry=0,m.integral_frozen,GREATEST(0,CAST(m.integral_frozen AS DECIMAL(65,0))-x.expiry)),
    m.update_time=NOW()
WHERE m.business_id=10 AND m.sharding_value=6 AND m.deleted=0
  AND (x.expiry>0 OR m.member_integral<>b.available OR NOT(m.freeze_points<=>b.frozen));

INSERT INTO points_log_archive_6
    (business_id,member_id,shard_no,archived_count,earned_points,spent_points,expired_points,
     refund_points,other_net_points,net_points,display_net_points,expired_without_log_points,first_source_time,last_source_time)
SELECT 10,x.member_id,6,x.cnt,x.earned,x.spent,x.legacy_expired,x.refunded,0,x.net,x.display_net,x.expiry,x.first_time,x.last_time
FROM exp_plan x WHERE TRUE
ON DUPLICATE KEY UPDATE
    first_source_time=IF(archived_count=0,VALUES(first_source_time),LEAST(first_source_time,VALUES(first_source_time))),
    last_source_time=IF(archived_count=0,VALUES(last_source_time),GREATEST(last_source_time,VALUES(last_source_time))),
    archived_count=archived_count+VALUES(archived_count),earned_points=earned_points+VALUES(earned_points),
    spent_points=spent_points+VALUES(spent_points),expired_points=expired_points+VALUES(expired_points),
    refund_points=refund_points+VALUES(refund_points),net_points=net_points+VALUES(net_points),
    display_net_points=display_net_points+VALUES(display_net_points),
    expired_without_log_points=expired_without_log_points+VALUES(expired_without_log_points);

DELETE p FROM exp_move x STRAIGHT_JOIN points_log_6 p ON p.points_log_id=x.id
WHERE p.business_id=10 AND p.sharding_value=6 AND p.deleted=0 AND p.member_id=x.member_id
  AND p.points_type=x.k AND p.points_change=x.amount AND p.create_time=x.t AND p.create_time<@expiry_cutoff
  AND p.points_log_status<=>x.st AND p.expire_settled_at<=>x.settled;
SET @removed=ROW_COUNT();

-- 4. 从物理表重新对账，整段核对成功才提交。异常账本和找不到的会员没有进入写入计划。
INSERT INTO exp_after
SELECT x.member_id,COALESCE(SUM(IF(p.points_type<>4,p.points_change,0)),0) AS live,
       COALESCE(SUM(IF(p.points_type=4,p.points_change,0)),0) AS frozen
FROM exp_plan x LEFT JOIN points_log_6 p ON p.business_id=10 AND p.sharding_value=6 AND p.deleted=0 AND p.member_id=x.member_id
GROUP BY x.member_id;
SELECT COUNT(*) INTO @mismatches FROM exp_plan x JOIN exp_book b ON b.member_id=x.member_id
JOIN exp_accounts orig ON orig.member_id=x.member_id JOIN exp_after t ON t.member_id=x.member_id
LEFT JOIN wx_member_6 m ON m.member_id=x.member_id AND m.business_id=10 AND m.sharding_value=6 AND m.deleted=0
LEFT JOIN points_log_archive_6 a ON a.business_id=10 AND a.member_id=x.member_id
WHERE a.member_id IS NULL OR m.member_id IS NULL OR a.archived_count<>b.old_count+x.cnt
   OR a.net_points-a.expired_without_log_points<>b.carry+x.net-x.expiry
   OR m.member_integral<>b.available-x.expiry OR m.member_integral<>t.live+a.net_points-a.expired_without_log_points
   OR NOT(m.freeze_points<=>b.frozen) OR t.frozen<>b.frozen
   OR NOT(m.integral_frozen<=>IF(x.expiry=0,orig.integral_frozen,GREATEST(0,CAST(orig.integral_frozen AS DECIMAL(65,0))-x.expiry)));
SELECT COUNT(*),COALESCE(SUM(cnt),0),COALESCE(SUM(expiry),0) INTO @handled,@planned,@expired FROM exp_plan;
SELECT COUNT(*) INTO @bad_books FROM exp_book WHERE bad>0 OR available NOT BETWEEN 0 AND 2147483647
  OR available>open_credit OR available+frozen>9223372036854775807;
SELECT (SELECT COUNT(*) FROM exp_members)-(SELECT COUNT(*) FROM exp_accounts) INTO @missing;
SET @finish=IF(@mismatches=0 AND @removed=@planned,'COMMIT','ROLLBACK');
PREPARE expiry_finish FROM @finish;
EXECUTE expiry_finish;
DEALLOCATE PREPARE expiry_finish;
SELECT 6 AS 分表,@expiry_cutoff AS 截止时间,@finish AS 事务结果,@mismatches AS 对账异常人数,
       @bad_books AS 跳过异常账本人数,@missing AS 缺少会员人数,
       IF(@finish='COMMIT',@handled,0) AS 实际处理会员,IF(@finish='COMMIT',@removed,0) AS 实际归档条数,
       IF(@finish='COMMIT',@expired,0) AS 实际过期积分;
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;

-- ==================== 7 号分表 ====================
-- 1. 找出有旧流水的会员。临时表仅存在于当前连接，单段可独立执行。
SET @expiry_cutoff = COALESCE(@expiry_cutoff, DATE_FORMAT(UTC_TIMESTAMP() + INTERVAL 8 HOUR - INTERVAL 27 DAY, '%Y-%m-28') - INTERVAL 1 YEAR);
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;
CREATE TEMPORARY TABLE exp_members (member_id BIGINT PRIMARY KEY) ENGINE=InnoDB;
INSERT INTO exp_members
SELECT DISTINCT member_id FROM points_log_7
WHERE business_id=10 AND sharding_value=7 AND deleted=0 AND create_time<@expiry_cutoff
  AND points_type IN (1,2,3,5,6) AND member_id>0 AND MOD(member_id,10)=7;

CREATE TEMPORARY TABLE exp_accounts (
    member_id BIGINT PRIMARY KEY, member_integral INT, integral_frozen BIGINT, freeze_points BIGINT
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_book (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0), open_credit DECIMAL(65,0), recent_credit DECIMAL(65,0), bad BIGINT, old_count BIGINT, carry DECIMAL(65,0), available DECIMAL(65,0), old_balance DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_refunds (
    id BIGINT PRIMARY KEY, member_id BIGINT, retained DECIMAL(65,0), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_move (
    id BIGINT PRIMARY KEY, member_id BIGINT, k INT, amount BIGINT, st INT, t DATETIME(6), settled DATETIME(6), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_plan (
    member_id BIGINT PRIMARY KEY, cnt BIGINT, net DECIMAL(65,0), display_net DECIMAL(65,0), earned DECIMAL(65,0), spent DECIMAL(65,0), legacy_expired DECIMAL(65,0), refunded DECIMAL(65,0), first_time DATETIME(6), last_time DATETIME(6), expiry DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_after (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0)
) ENGINE=InnoDB;

SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
INSERT INTO exp_accounts
SELECT m.member_id, m.member_integral, m.integral_frozen, m.freeze_points
FROM exp_members c STRAIGHT_JOIN wx_member_7 m ON m.member_id=c.member_id
WHERE m.business_id=10 AND m.sharding_value=7 AND m.deleted=0
ORDER BY m.member_id FOR UPDATE;

-- 2. 同一会员一次汇总完整在线账本。可用含历史结转，冻结单独核对。
INSERT INTO exp_book
SELECT q.*, COALESCE(a.archived_count,0) AS old_count,
       COALESCE(a.net_points-a.expired_without_log_points,0) AS carry,
       q.live+COALESCE(a.net_points-a.expired_without_log_points,0) AS available,
       GREATEST(0,q.live+COALESCE(a.net_points-a.expired_without_log_points,0)-q.recent_credit) AS old_balance
FROM (
    SELECT p.member_id,
           SUM(IF(p.points_type<>4,p.points_change,0)) AS live,
           SUM(IF(p.points_type=4,p.points_change,0)) AS frozen,
           SUM(IF((p.points_type=1 AND p.expire_settled_at IS NULL) OR p.points_type=6,p.points_change,0)) AS open_credit,
           SUM(IF(p.create_time>=@expiry_cutoff AND ((p.points_type=1 AND p.expire_settled_at IS NULL)
                  OR p.points_type=6),p.points_change,0)) AS recent_credit,
           SUM(p.points_change IS NULL OR p.points_type IS NULL OR p.points_type NOT IN (1,2,3,4,5,6)
               OR (p.points_type<>4 AND p.create_time IS NULL) OR (p.points_type IN (1,4,6) AND p.points_change<0)
               OR (p.points_type IN (2,5) AND p.points_change>0) OR (p.points_type=3 AND p.points_change>=0)) AS bad
    FROM exp_accounts m STRAIGHT_JOIN points_log_7 p
      ON p.business_id=10 AND p.sharding_value=7 AND p.member_id=m.member_id AND p.deleted=0
    GROUP BY p.member_id
) q LEFT JOIN points_log_archive_7 a ON a.business_id=10 AND a.member_id=q.member_id;

-- 按创建时间、流水ID从新到旧分配可用余额。只对旧退回计算其前面的入账，
-- 未用完的退回整条保留；其占用的余额从本次应过期的旧积分中扣除。
INSERT INTO exp_refunds
SELECT r.points_log_id AS id,r.member_id,
       LEAST(r.points_change,GREATEST(0,b.old_balance-COALESCE(SUM(n.points_change),0))) AS retained
FROM exp_book b JOIN points_log_7 r ON r.member_id=b.member_id
  AND r.business_id=10 AND r.sharding_value=7 AND r.deleted=0 AND r.points_type=6
  AND r.points_change>0 AND r.create_time<@expiry_cutoff
LEFT JOIN points_log_7 n ON n.member_id=r.member_id AND n.business_id=10 AND n.sharding_value=7 AND n.deleted=0
  AND n.create_time<@expiry_cutoff AND (n.create_time>r.create_time OR (n.create_time=r.create_time AND n.points_log_id>r.points_log_id))
  AND (n.points_type=6 OR (n.points_type=1 AND n.expire_settled_at IS NULL))
WHERE b.bad=0 AND b.old_balance>0 AND b.available BETWEEN 0 AND 2147483647
  AND b.available<=b.open_credit AND b.available+b.frozen<=9223372036854775807
GROUP BY r.points_log_id,r.member_id,r.points_change,b.old_balance;

INSERT INTO exp_move
SELECT p.points_log_id AS id,p.member_id,p.points_type AS k,p.points_change AS amount,
       p.points_log_status AS st,p.create_time AS t,p.expire_settled_at AS settled
FROM exp_book b JOIN points_log_7 p ON p.member_id=b.member_id
  AND p.business_id=10 AND p.sharding_value=7 AND p.deleted=0
LEFT JOIN exp_refunds r ON r.id=p.points_log_id
WHERE p.create_time<@expiry_cutoff AND p.points_type IN (1,2,3,5,6) AND COALESCE(r.retained,0)=0
  AND b.bad=0 AND b.available BETWEEN 0 AND 2147483647 AND b.available<=b.open_credit
  AND b.available+b.frozen<=9223372036854775807;

INSERT INTO exp_plan
SELECT x.*, b.old_balance-COALESCE(r.retained,0) AS expiry
FROM (
    SELECT member_id,COUNT(*) AS cnt,SUM(amount) AS net,SUM(IF(st<>3,amount,0)) AS display_net,
           SUM(IF(k=1,amount,0)) AS earned,-SUM(IF(k IN (2,5),amount,0)) AS spent,
           -SUM(IF(k=3,amount,0)) AS legacy_expired,SUM(IF(k=6,amount,0)) AS refunded,
           MIN(t) AS first_time,MAX(t) AS last_time
    FROM exp_move GROUP BY member_id
) x JOIN exp_book b ON b.member_id=x.member_id
LEFT JOIN (SELECT member_id,SUM(retained) AS retained FROM exp_refunds GROUP BY member_id) r ON r.member_id=x.member_id;

-- 3. 整表集合更新：修正可用和冻结余额，扣此次过期，累计积分最低为零。
UPDATE wx_member_7 m JOIN exp_plan x ON x.member_id=m.member_id
JOIN exp_book b ON b.member_id=m.member_id
SET m.member_integral=b.available-x.expiry, m.freeze_points=b.frozen,
    m.integral_frozen=IF(x.expiry=0,m.integral_frozen,GREATEST(0,CAST(m.integral_frozen AS DECIMAL(65,0))-x.expiry)),
    m.update_time=NOW()
WHERE m.business_id=10 AND m.sharding_value=7 AND m.deleted=0
  AND (x.expiry>0 OR m.member_integral<>b.available OR NOT(m.freeze_points<=>b.frozen));

INSERT INTO points_log_archive_7
    (business_id,member_id,shard_no,archived_count,earned_points,spent_points,expired_points,
     refund_points,other_net_points,net_points,display_net_points,expired_without_log_points,first_source_time,last_source_time)
SELECT 10,x.member_id,7,x.cnt,x.earned,x.spent,x.legacy_expired,x.refunded,0,x.net,x.display_net,x.expiry,x.first_time,x.last_time
FROM exp_plan x WHERE TRUE
ON DUPLICATE KEY UPDATE
    first_source_time=IF(archived_count=0,VALUES(first_source_time),LEAST(first_source_time,VALUES(first_source_time))),
    last_source_time=IF(archived_count=0,VALUES(last_source_time),GREATEST(last_source_time,VALUES(last_source_time))),
    archived_count=archived_count+VALUES(archived_count),earned_points=earned_points+VALUES(earned_points),
    spent_points=spent_points+VALUES(spent_points),expired_points=expired_points+VALUES(expired_points),
    refund_points=refund_points+VALUES(refund_points),net_points=net_points+VALUES(net_points),
    display_net_points=display_net_points+VALUES(display_net_points),
    expired_without_log_points=expired_without_log_points+VALUES(expired_without_log_points);

DELETE p FROM exp_move x STRAIGHT_JOIN points_log_7 p ON p.points_log_id=x.id
WHERE p.business_id=10 AND p.sharding_value=7 AND p.deleted=0 AND p.member_id=x.member_id
  AND p.points_type=x.k AND p.points_change=x.amount AND p.create_time=x.t AND p.create_time<@expiry_cutoff
  AND p.points_log_status<=>x.st AND p.expire_settled_at<=>x.settled;
SET @removed=ROW_COUNT();

-- 4. 从物理表重新对账，整段核对成功才提交。异常账本和找不到的会员没有进入写入计划。
INSERT INTO exp_after
SELECT x.member_id,COALESCE(SUM(IF(p.points_type<>4,p.points_change,0)),0) AS live,
       COALESCE(SUM(IF(p.points_type=4,p.points_change,0)),0) AS frozen
FROM exp_plan x LEFT JOIN points_log_7 p ON p.business_id=10 AND p.sharding_value=7 AND p.deleted=0 AND p.member_id=x.member_id
GROUP BY x.member_id;
SELECT COUNT(*) INTO @mismatches FROM exp_plan x JOIN exp_book b ON b.member_id=x.member_id
JOIN exp_accounts orig ON orig.member_id=x.member_id JOIN exp_after t ON t.member_id=x.member_id
LEFT JOIN wx_member_7 m ON m.member_id=x.member_id AND m.business_id=10 AND m.sharding_value=7 AND m.deleted=0
LEFT JOIN points_log_archive_7 a ON a.business_id=10 AND a.member_id=x.member_id
WHERE a.member_id IS NULL OR m.member_id IS NULL OR a.archived_count<>b.old_count+x.cnt
   OR a.net_points-a.expired_without_log_points<>b.carry+x.net-x.expiry
   OR m.member_integral<>b.available-x.expiry OR m.member_integral<>t.live+a.net_points-a.expired_without_log_points
   OR NOT(m.freeze_points<=>b.frozen) OR t.frozen<>b.frozen
   OR NOT(m.integral_frozen<=>IF(x.expiry=0,orig.integral_frozen,GREATEST(0,CAST(orig.integral_frozen AS DECIMAL(65,0))-x.expiry)));
SELECT COUNT(*),COALESCE(SUM(cnt),0),COALESCE(SUM(expiry),0) INTO @handled,@planned,@expired FROM exp_plan;
SELECT COUNT(*) INTO @bad_books FROM exp_book WHERE bad>0 OR available NOT BETWEEN 0 AND 2147483647
  OR available>open_credit OR available+frozen>9223372036854775807;
SELECT (SELECT COUNT(*) FROM exp_members)-(SELECT COUNT(*) FROM exp_accounts) INTO @missing;
SET @finish=IF(@mismatches=0 AND @removed=@planned,'COMMIT','ROLLBACK');
PREPARE expiry_finish FROM @finish;
EXECUTE expiry_finish;
DEALLOCATE PREPARE expiry_finish;
SELECT 7 AS 分表,@expiry_cutoff AS 截止时间,@finish AS 事务结果,@mismatches AS 对账异常人数,
       @bad_books AS 跳过异常账本人数,@missing AS 缺少会员人数,
       IF(@finish='COMMIT',@handled,0) AS 实际处理会员,IF(@finish='COMMIT',@removed,0) AS 实际归档条数,
       IF(@finish='COMMIT',@expired,0) AS 实际过期积分;
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;

-- ==================== 8 号分表 ====================
-- 1. 找出有旧流水的会员。临时表仅存在于当前连接，单段可独立执行。
SET @expiry_cutoff = COALESCE(@expiry_cutoff, DATE_FORMAT(UTC_TIMESTAMP() + INTERVAL 8 HOUR - INTERVAL 27 DAY, '%Y-%m-28') - INTERVAL 1 YEAR);
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;
CREATE TEMPORARY TABLE exp_members (member_id BIGINT PRIMARY KEY) ENGINE=InnoDB;
INSERT INTO exp_members
SELECT DISTINCT member_id FROM points_log_8
WHERE business_id=10 AND sharding_value=8 AND deleted=0 AND create_time<@expiry_cutoff
  AND points_type IN (1,2,3,5,6) AND member_id>0 AND MOD(member_id,10)=8;

CREATE TEMPORARY TABLE exp_accounts (
    member_id BIGINT PRIMARY KEY, member_integral INT, integral_frozen BIGINT, freeze_points BIGINT
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_book (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0), open_credit DECIMAL(65,0), recent_credit DECIMAL(65,0), bad BIGINT, old_count BIGINT, carry DECIMAL(65,0), available DECIMAL(65,0), old_balance DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_refunds (
    id BIGINT PRIMARY KEY, member_id BIGINT, retained DECIMAL(65,0), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_move (
    id BIGINT PRIMARY KEY, member_id BIGINT, k INT, amount BIGINT, st INT, t DATETIME(6), settled DATETIME(6), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_plan (
    member_id BIGINT PRIMARY KEY, cnt BIGINT, net DECIMAL(65,0), display_net DECIMAL(65,0), earned DECIMAL(65,0), spent DECIMAL(65,0), legacy_expired DECIMAL(65,0), refunded DECIMAL(65,0), first_time DATETIME(6), last_time DATETIME(6), expiry DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_after (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0)
) ENGINE=InnoDB;

SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
INSERT INTO exp_accounts
SELECT m.member_id, m.member_integral, m.integral_frozen, m.freeze_points
FROM exp_members c STRAIGHT_JOIN wx_member_8 m ON m.member_id=c.member_id
WHERE m.business_id=10 AND m.sharding_value=8 AND m.deleted=0
ORDER BY m.member_id FOR UPDATE;

-- 2. 同一会员一次汇总完整在线账本。可用含历史结转，冻结单独核对。
INSERT INTO exp_book
SELECT q.*, COALESCE(a.archived_count,0) AS old_count,
       COALESCE(a.net_points-a.expired_without_log_points,0) AS carry,
       q.live+COALESCE(a.net_points-a.expired_without_log_points,0) AS available,
       GREATEST(0,q.live+COALESCE(a.net_points-a.expired_without_log_points,0)-q.recent_credit) AS old_balance
FROM (
    SELECT p.member_id,
           SUM(IF(p.points_type<>4,p.points_change,0)) AS live,
           SUM(IF(p.points_type=4,p.points_change,0)) AS frozen,
           SUM(IF((p.points_type=1 AND p.expire_settled_at IS NULL) OR p.points_type=6,p.points_change,0)) AS open_credit,
           SUM(IF(p.create_time>=@expiry_cutoff AND ((p.points_type=1 AND p.expire_settled_at IS NULL)
                  OR p.points_type=6),p.points_change,0)) AS recent_credit,
           SUM(p.points_change IS NULL OR p.points_type IS NULL OR p.points_type NOT IN (1,2,3,4,5,6)
               OR (p.points_type<>4 AND p.create_time IS NULL) OR (p.points_type IN (1,4,6) AND p.points_change<0)
               OR (p.points_type IN (2,5) AND p.points_change>0) OR (p.points_type=3 AND p.points_change>=0)) AS bad
    FROM exp_accounts m STRAIGHT_JOIN points_log_8 p
      ON p.business_id=10 AND p.sharding_value=8 AND p.member_id=m.member_id AND p.deleted=0
    GROUP BY p.member_id
) q LEFT JOIN points_log_archive_8 a ON a.business_id=10 AND a.member_id=q.member_id;

-- 按创建时间、流水ID从新到旧分配可用余额。只对旧退回计算其前面的入账，
-- 未用完的退回整条保留；其占用的余额从本次应过期的旧积分中扣除。
INSERT INTO exp_refunds
SELECT r.points_log_id AS id,r.member_id,
       LEAST(r.points_change,GREATEST(0,b.old_balance-COALESCE(SUM(n.points_change),0))) AS retained
FROM exp_book b JOIN points_log_8 r ON r.member_id=b.member_id
  AND r.business_id=10 AND r.sharding_value=8 AND r.deleted=0 AND r.points_type=6
  AND r.points_change>0 AND r.create_time<@expiry_cutoff
LEFT JOIN points_log_8 n ON n.member_id=r.member_id AND n.business_id=10 AND n.sharding_value=8 AND n.deleted=0
  AND n.create_time<@expiry_cutoff AND (n.create_time>r.create_time OR (n.create_time=r.create_time AND n.points_log_id>r.points_log_id))
  AND (n.points_type=6 OR (n.points_type=1 AND n.expire_settled_at IS NULL))
WHERE b.bad=0 AND b.old_balance>0 AND b.available BETWEEN 0 AND 2147483647
  AND b.available<=b.open_credit AND b.available+b.frozen<=9223372036854775807
GROUP BY r.points_log_id,r.member_id,r.points_change,b.old_balance;

INSERT INTO exp_move
SELECT p.points_log_id AS id,p.member_id,p.points_type AS k,p.points_change AS amount,
       p.points_log_status AS st,p.create_time AS t,p.expire_settled_at AS settled
FROM exp_book b JOIN points_log_8 p ON p.member_id=b.member_id
  AND p.business_id=10 AND p.sharding_value=8 AND p.deleted=0
LEFT JOIN exp_refunds r ON r.id=p.points_log_id
WHERE p.create_time<@expiry_cutoff AND p.points_type IN (1,2,3,5,6) AND COALESCE(r.retained,0)=0
  AND b.bad=0 AND b.available BETWEEN 0 AND 2147483647 AND b.available<=b.open_credit
  AND b.available+b.frozen<=9223372036854775807;

INSERT INTO exp_plan
SELECT x.*, b.old_balance-COALESCE(r.retained,0) AS expiry
FROM (
    SELECT member_id,COUNT(*) AS cnt,SUM(amount) AS net,SUM(IF(st<>3,amount,0)) AS display_net,
           SUM(IF(k=1,amount,0)) AS earned,-SUM(IF(k IN (2,5),amount,0)) AS spent,
           -SUM(IF(k=3,amount,0)) AS legacy_expired,SUM(IF(k=6,amount,0)) AS refunded,
           MIN(t) AS first_time,MAX(t) AS last_time
    FROM exp_move GROUP BY member_id
) x JOIN exp_book b ON b.member_id=x.member_id
LEFT JOIN (SELECT member_id,SUM(retained) AS retained FROM exp_refunds GROUP BY member_id) r ON r.member_id=x.member_id;

-- 3. 整表集合更新：修正可用和冻结余额，扣此次过期，累计积分最低为零。
UPDATE wx_member_8 m JOIN exp_plan x ON x.member_id=m.member_id
JOIN exp_book b ON b.member_id=m.member_id
SET m.member_integral=b.available-x.expiry, m.freeze_points=b.frozen,
    m.integral_frozen=IF(x.expiry=0,m.integral_frozen,GREATEST(0,CAST(m.integral_frozen AS DECIMAL(65,0))-x.expiry)),
    m.update_time=NOW()
WHERE m.business_id=10 AND m.sharding_value=8 AND m.deleted=0
  AND (x.expiry>0 OR m.member_integral<>b.available OR NOT(m.freeze_points<=>b.frozen));

INSERT INTO points_log_archive_8
    (business_id,member_id,shard_no,archived_count,earned_points,spent_points,expired_points,
     refund_points,other_net_points,net_points,display_net_points,expired_without_log_points,first_source_time,last_source_time)
SELECT 10,x.member_id,8,x.cnt,x.earned,x.spent,x.legacy_expired,x.refunded,0,x.net,x.display_net,x.expiry,x.first_time,x.last_time
FROM exp_plan x WHERE TRUE
ON DUPLICATE KEY UPDATE
    first_source_time=IF(archived_count=0,VALUES(first_source_time),LEAST(first_source_time,VALUES(first_source_time))),
    last_source_time=IF(archived_count=0,VALUES(last_source_time),GREATEST(last_source_time,VALUES(last_source_time))),
    archived_count=archived_count+VALUES(archived_count),earned_points=earned_points+VALUES(earned_points),
    spent_points=spent_points+VALUES(spent_points),expired_points=expired_points+VALUES(expired_points),
    refund_points=refund_points+VALUES(refund_points),net_points=net_points+VALUES(net_points),
    display_net_points=display_net_points+VALUES(display_net_points),
    expired_without_log_points=expired_without_log_points+VALUES(expired_without_log_points);

DELETE p FROM exp_move x STRAIGHT_JOIN points_log_8 p ON p.points_log_id=x.id
WHERE p.business_id=10 AND p.sharding_value=8 AND p.deleted=0 AND p.member_id=x.member_id
  AND p.points_type=x.k AND p.points_change=x.amount AND p.create_time=x.t AND p.create_time<@expiry_cutoff
  AND p.points_log_status<=>x.st AND p.expire_settled_at<=>x.settled;
SET @removed=ROW_COUNT();

-- 4. 从物理表重新对账，整段核对成功才提交。异常账本和找不到的会员没有进入写入计划。
INSERT INTO exp_after
SELECT x.member_id,COALESCE(SUM(IF(p.points_type<>4,p.points_change,0)),0) AS live,
       COALESCE(SUM(IF(p.points_type=4,p.points_change,0)),0) AS frozen
FROM exp_plan x LEFT JOIN points_log_8 p ON p.business_id=10 AND p.sharding_value=8 AND p.deleted=0 AND p.member_id=x.member_id
GROUP BY x.member_id;
SELECT COUNT(*) INTO @mismatches FROM exp_plan x JOIN exp_book b ON b.member_id=x.member_id
JOIN exp_accounts orig ON orig.member_id=x.member_id JOIN exp_after t ON t.member_id=x.member_id
LEFT JOIN wx_member_8 m ON m.member_id=x.member_id AND m.business_id=10 AND m.sharding_value=8 AND m.deleted=0
LEFT JOIN points_log_archive_8 a ON a.business_id=10 AND a.member_id=x.member_id
WHERE a.member_id IS NULL OR m.member_id IS NULL OR a.archived_count<>b.old_count+x.cnt
   OR a.net_points-a.expired_without_log_points<>b.carry+x.net-x.expiry
   OR m.member_integral<>b.available-x.expiry OR m.member_integral<>t.live+a.net_points-a.expired_without_log_points
   OR NOT(m.freeze_points<=>b.frozen) OR t.frozen<>b.frozen
   OR NOT(m.integral_frozen<=>IF(x.expiry=0,orig.integral_frozen,GREATEST(0,CAST(orig.integral_frozen AS DECIMAL(65,0))-x.expiry)));
SELECT COUNT(*),COALESCE(SUM(cnt),0),COALESCE(SUM(expiry),0) INTO @handled,@planned,@expired FROM exp_plan;
SELECT COUNT(*) INTO @bad_books FROM exp_book WHERE bad>0 OR available NOT BETWEEN 0 AND 2147483647
  OR available>open_credit OR available+frozen>9223372036854775807;
SELECT (SELECT COUNT(*) FROM exp_members)-(SELECT COUNT(*) FROM exp_accounts) INTO @missing;
SET @finish=IF(@mismatches=0 AND @removed=@planned,'COMMIT','ROLLBACK');
PREPARE expiry_finish FROM @finish;
EXECUTE expiry_finish;
DEALLOCATE PREPARE expiry_finish;
SELECT 8 AS 分表,@expiry_cutoff AS 截止时间,@finish AS 事务结果,@mismatches AS 对账异常人数,
       @bad_books AS 跳过异常账本人数,@missing AS 缺少会员人数,
       IF(@finish='COMMIT',@handled,0) AS 实际处理会员,IF(@finish='COMMIT',@removed,0) AS 实际归档条数,
       IF(@finish='COMMIT',@expired,0) AS 实际过期积分;
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;

-- ==================== 9 号分表 ====================
-- 1. 找出有旧流水的会员。临时表仅存在于当前连接，单段可独立执行。
SET @expiry_cutoff = COALESCE(@expiry_cutoff, DATE_FORMAT(UTC_TIMESTAMP() + INTERVAL 8 HOUR - INTERVAL 27 DAY, '%Y-%m-28') - INTERVAL 1 YEAR);
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;
CREATE TEMPORARY TABLE exp_members (member_id BIGINT PRIMARY KEY) ENGINE=InnoDB;
INSERT INTO exp_members
SELECT DISTINCT member_id FROM points_log_9
WHERE business_id=10 AND sharding_value=9 AND deleted=0 AND create_time<@expiry_cutoff
  AND points_type IN (1,2,3,5,6) AND member_id>0 AND MOD(member_id,10)=9;

CREATE TEMPORARY TABLE exp_accounts (
    member_id BIGINT PRIMARY KEY, member_integral INT, integral_frozen BIGINT, freeze_points BIGINT
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_book (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0), open_credit DECIMAL(65,0), recent_credit DECIMAL(65,0), bad BIGINT, old_count BIGINT, carry DECIMAL(65,0), available DECIMAL(65,0), old_balance DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_refunds (
    id BIGINT PRIMARY KEY, member_id BIGINT, retained DECIMAL(65,0), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_move (
    id BIGINT PRIMARY KEY, member_id BIGINT, k INT, amount BIGINT, st INT, t DATETIME(6), settled DATETIME(6), KEY(member_id)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_plan (
    member_id BIGINT PRIMARY KEY, cnt BIGINT, net DECIMAL(65,0), display_net DECIMAL(65,0), earned DECIMAL(65,0), spent DECIMAL(65,0), legacy_expired DECIMAL(65,0), refunded DECIMAL(65,0), first_time DATETIME(6), last_time DATETIME(6), expiry DECIMAL(65,0)
) ENGINE=InnoDB;
CREATE TEMPORARY TABLE exp_after (
    member_id BIGINT PRIMARY KEY, live DECIMAL(65,0), frozen DECIMAL(65,0)
) ENGINE=InnoDB;

SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
START TRANSACTION;
INSERT INTO exp_accounts
SELECT m.member_id, m.member_integral, m.integral_frozen, m.freeze_points
FROM exp_members c STRAIGHT_JOIN wx_member_9 m ON m.member_id=c.member_id
WHERE m.business_id=10 AND m.sharding_value=9 AND m.deleted=0
ORDER BY m.member_id FOR UPDATE;

-- 2. 同一会员一次汇总完整在线账本。可用含历史结转，冻结单独核对。
INSERT INTO exp_book
SELECT q.*, COALESCE(a.archived_count,0) AS old_count,
       COALESCE(a.net_points-a.expired_without_log_points,0) AS carry,
       q.live+COALESCE(a.net_points-a.expired_without_log_points,0) AS available,
       GREATEST(0,q.live+COALESCE(a.net_points-a.expired_without_log_points,0)-q.recent_credit) AS old_balance
FROM (
    SELECT p.member_id,
           SUM(IF(p.points_type<>4,p.points_change,0)) AS live,
           SUM(IF(p.points_type=4,p.points_change,0)) AS frozen,
           SUM(IF((p.points_type=1 AND p.expire_settled_at IS NULL) OR p.points_type=6,p.points_change,0)) AS open_credit,
           SUM(IF(p.create_time>=@expiry_cutoff AND ((p.points_type=1 AND p.expire_settled_at IS NULL)
                  OR p.points_type=6),p.points_change,0)) AS recent_credit,
           SUM(p.points_change IS NULL OR p.points_type IS NULL OR p.points_type NOT IN (1,2,3,4,5,6)
               OR (p.points_type<>4 AND p.create_time IS NULL) OR (p.points_type IN (1,4,6) AND p.points_change<0)
               OR (p.points_type IN (2,5) AND p.points_change>0) OR (p.points_type=3 AND p.points_change>=0)) AS bad
    FROM exp_accounts m STRAIGHT_JOIN points_log_9 p
      ON p.business_id=10 AND p.sharding_value=9 AND p.member_id=m.member_id AND p.deleted=0
    GROUP BY p.member_id
) q LEFT JOIN points_log_archive_9 a ON a.business_id=10 AND a.member_id=q.member_id;

-- 按创建时间、流水ID从新到旧分配可用余额。只对旧退回计算其前面的入账，
-- 未用完的退回整条保留；其占用的余额从本次应过期的旧积分中扣除。
INSERT INTO exp_refunds
SELECT r.points_log_id AS id,r.member_id,
       LEAST(r.points_change,GREATEST(0,b.old_balance-COALESCE(SUM(n.points_change),0))) AS retained
FROM exp_book b JOIN points_log_9 r ON r.member_id=b.member_id
  AND r.business_id=10 AND r.sharding_value=9 AND r.deleted=0 AND r.points_type=6
  AND r.points_change>0 AND r.create_time<@expiry_cutoff
LEFT JOIN points_log_9 n ON n.member_id=r.member_id AND n.business_id=10 AND n.sharding_value=9 AND n.deleted=0
  AND n.create_time<@expiry_cutoff AND (n.create_time>r.create_time OR (n.create_time=r.create_time AND n.points_log_id>r.points_log_id))
  AND (n.points_type=6 OR (n.points_type=1 AND n.expire_settled_at IS NULL))
WHERE b.bad=0 AND b.old_balance>0 AND b.available BETWEEN 0 AND 2147483647
  AND b.available<=b.open_credit AND b.available+b.frozen<=9223372036854775807
GROUP BY r.points_log_id,r.member_id,r.points_change,b.old_balance;

INSERT INTO exp_move
SELECT p.points_log_id AS id,p.member_id,p.points_type AS k,p.points_change AS amount,
       p.points_log_status AS st,p.create_time AS t,p.expire_settled_at AS settled
FROM exp_book b JOIN points_log_9 p ON p.member_id=b.member_id
  AND p.business_id=10 AND p.sharding_value=9 AND p.deleted=0
LEFT JOIN exp_refunds r ON r.id=p.points_log_id
WHERE p.create_time<@expiry_cutoff AND p.points_type IN (1,2,3,5,6) AND COALESCE(r.retained,0)=0
  AND b.bad=0 AND b.available BETWEEN 0 AND 2147483647 AND b.available<=b.open_credit
  AND b.available+b.frozen<=9223372036854775807;

INSERT INTO exp_plan
SELECT x.*, b.old_balance-COALESCE(r.retained,0) AS expiry
FROM (
    SELECT member_id,COUNT(*) AS cnt,SUM(amount) AS net,SUM(IF(st<>3,amount,0)) AS display_net,
           SUM(IF(k=1,amount,0)) AS earned,-SUM(IF(k IN (2,5),amount,0)) AS spent,
           -SUM(IF(k=3,amount,0)) AS legacy_expired,SUM(IF(k=6,amount,0)) AS refunded,
           MIN(t) AS first_time,MAX(t) AS last_time
    FROM exp_move GROUP BY member_id
) x JOIN exp_book b ON b.member_id=x.member_id
LEFT JOIN (SELECT member_id,SUM(retained) AS retained FROM exp_refunds GROUP BY member_id) r ON r.member_id=x.member_id;

-- 3. 整表集合更新：修正可用和冻结余额，扣此次过期，累计积分最低为零。
UPDATE wx_member_9 m JOIN exp_plan x ON x.member_id=m.member_id
JOIN exp_book b ON b.member_id=m.member_id
SET m.member_integral=b.available-x.expiry, m.freeze_points=b.frozen,
    m.integral_frozen=IF(x.expiry=0,m.integral_frozen,GREATEST(0,CAST(m.integral_frozen AS DECIMAL(65,0))-x.expiry)),
    m.update_time=NOW()
WHERE m.business_id=10 AND m.sharding_value=9 AND m.deleted=0
  AND (x.expiry>0 OR m.member_integral<>b.available OR NOT(m.freeze_points<=>b.frozen));

INSERT INTO points_log_archive_9
    (business_id,member_id,shard_no,archived_count,earned_points,spent_points,expired_points,
     refund_points,other_net_points,net_points,display_net_points,expired_without_log_points,first_source_time,last_source_time)
SELECT 10,x.member_id,9,x.cnt,x.earned,x.spent,x.legacy_expired,x.refunded,0,x.net,x.display_net,x.expiry,x.first_time,x.last_time
FROM exp_plan x WHERE TRUE
ON DUPLICATE KEY UPDATE
    first_source_time=IF(archived_count=0,VALUES(first_source_time),LEAST(first_source_time,VALUES(first_source_time))),
    last_source_time=IF(archived_count=0,VALUES(last_source_time),GREATEST(last_source_time,VALUES(last_source_time))),
    archived_count=archived_count+VALUES(archived_count),earned_points=earned_points+VALUES(earned_points),
    spent_points=spent_points+VALUES(spent_points),expired_points=expired_points+VALUES(expired_points),
    refund_points=refund_points+VALUES(refund_points),net_points=net_points+VALUES(net_points),
    display_net_points=display_net_points+VALUES(display_net_points),
    expired_without_log_points=expired_without_log_points+VALUES(expired_without_log_points);

DELETE p FROM exp_move x STRAIGHT_JOIN points_log_9 p ON p.points_log_id=x.id
WHERE p.business_id=10 AND p.sharding_value=9 AND p.deleted=0 AND p.member_id=x.member_id
  AND p.points_type=x.k AND p.points_change=x.amount AND p.create_time=x.t AND p.create_time<@expiry_cutoff
  AND p.points_log_status<=>x.st AND p.expire_settled_at<=>x.settled;
SET @removed=ROW_COUNT();

-- 4. 从物理表重新对账，整段核对成功才提交。异常账本和找不到的会员没有进入写入计划。
INSERT INTO exp_after
SELECT x.member_id,COALESCE(SUM(IF(p.points_type<>4,p.points_change,0)),0) AS live,
       COALESCE(SUM(IF(p.points_type=4,p.points_change,0)),0) AS frozen
FROM exp_plan x LEFT JOIN points_log_9 p ON p.business_id=10 AND p.sharding_value=9 AND p.deleted=0 AND p.member_id=x.member_id
GROUP BY x.member_id;
SELECT COUNT(*) INTO @mismatches FROM exp_plan x JOIN exp_book b ON b.member_id=x.member_id
JOIN exp_accounts orig ON orig.member_id=x.member_id JOIN exp_after t ON t.member_id=x.member_id
LEFT JOIN wx_member_9 m ON m.member_id=x.member_id AND m.business_id=10 AND m.sharding_value=9 AND m.deleted=0
LEFT JOIN points_log_archive_9 a ON a.business_id=10 AND a.member_id=x.member_id
WHERE a.member_id IS NULL OR m.member_id IS NULL OR a.archived_count<>b.old_count+x.cnt
   OR a.net_points-a.expired_without_log_points<>b.carry+x.net-x.expiry
   OR m.member_integral<>b.available-x.expiry OR m.member_integral<>t.live+a.net_points-a.expired_without_log_points
   OR NOT(m.freeze_points<=>b.frozen) OR t.frozen<>b.frozen
   OR NOT(m.integral_frozen<=>IF(x.expiry=0,orig.integral_frozen,GREATEST(0,CAST(orig.integral_frozen AS DECIMAL(65,0))-x.expiry)));
SELECT COUNT(*),COALESCE(SUM(cnt),0),COALESCE(SUM(expiry),0) INTO @handled,@planned,@expired FROM exp_plan;
SELECT COUNT(*) INTO @bad_books FROM exp_book WHERE bad>0 OR available NOT BETWEEN 0 AND 2147483647
  OR available>open_credit OR available+frozen>9223372036854775807;
SELECT (SELECT COUNT(*) FROM exp_members)-(SELECT COUNT(*) FROM exp_accounts) INTO @missing;
SET @finish=IF(@mismatches=0 AND @removed=@planned,'COMMIT','ROLLBACK');
PREPARE expiry_finish FROM @finish;
EXECUTE expiry_finish;
DEALLOCATE PREPARE expiry_finish;
SELECT 9 AS 分表,@expiry_cutoff AS 截止时间,@finish AS 事务结果,@mismatches AS 对账异常人数,
       @bad_books AS 跳过异常账本人数,@missing AS 缺少会员人数,
       IF(@finish='COMMIT',@handled,0) AS 实际处理会员,IF(@finish='COMMIT',@removed,0) AS 实际归档条数,
       IF(@finish='COMMIT',@expired,0) AS 实际过期积分;
DROP TEMPORARY TABLE IF EXISTS exp_members, exp_accounts, exp_book, exp_refunds, exp_move, exp_plan, exp_after;
