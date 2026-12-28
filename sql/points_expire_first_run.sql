-- 首次历史积分清理 · ② 执行修复和实际对账（MySQL 5.7/8.0，项目 10）
-- 无需传参。整份脚本依次跑 0～9 号分表，按创建时间和流水ID自动翻页，每页 100 条。
-- 上海时间每月 28 日零点切换周期，取最近已到的 28 日零点减一年，只选严格早于该截止点的流水。
-- 减 27 天定位所属结算月，确保 1～27 日补跑沿用上个周期。
-- 获取(1)先结算再归档，消费(2/5)、旧过期(3)、无剩余的退回(6)也可归档。冻结(4)和仍有余额的退回继续在线。
-- 依赖已建的全部会员、流水、归档分表及流水 expire_settled_at、idx_points_archive_scan、idx_points_archive_member。
-- 使用无未提交事务的独立自动提交连接。每个会员独立处理，续跑重算仍在线的流水。
-- 执行会扣款、累加归档和物理删除原表流水，每个会员对账成功后提交。
-- 执行前暂停同项目旧版过期任务、其他归档修复及绕过会员行锁的积分写入。

DROP PROCEDURE IF EXISTS run_points_expiry_all_shards;
DELIMITER $$
CREATE PROCEDURE run_points_expiry_all_shards()
SQL SECURITY INVOKER
BEGIN
    DECLARE v_shard INT DEFAULT 0;
    DECLARE v_cutoff DATETIME DEFAULT DATE_FORMAT(UTC_TIMESTAMP() + INTERVAL 8 HOUR - INTERVAL 27 DAY, '%Y-%m-28') - INTERVAL 1 YEAR;
    DECLARE v_page_size INT DEFAULT 100;
    DECLARE v_after_time,v_next_time DATETIME(6);
    DECLARE v_after_id,v_next_id,v_member BIGINT;
    DECLARE v_rows,v_count,v_scanned INT;
    DECLARE v_shard_scanned,v_bad_routes BIGINT;
    DECLARE v_earned,v_legacy,v_display,v_expiry,v_spent,v_refunded,v_net DECIMAL(65,0);
    DECLARE v_first,v_last DATETIME(6);
    DECLARE v_wait BIGINT DEFAULT @@SESSION.innodb_lock_wait_timeout;
    DECLARE v_open_credit,v_recent_credit,v_unallocated DECIMAL(65,0);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK AND NO CHAIN NO RELEASE;
        SET SESSION innodb_lock_wait_timeout=v_wait;
        DROP TEMPORARY TABLE IF EXISTS tmp_exp_seed,tmp_exp_book,tmp_exp_move,tmp_exp_result,tmp_exp_run;
        RESIGNAL;
    END;

    IF NOT @@SESSION.autocommit THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='请在独立的自动提交连接中执行';
    END IF;

    -- 确认全部分表支持事务，且清理所需字段与索引齐全。
    IF (SELECT COUNT(*) FROM information_schema.tables
        WHERE table_schema=DATABASE() AND table_type='BASE TABLE' AND engine='InnoDB'
          AND table_name REGEXP '^(wx_member|points_log|points_log_archive)_[0-9]$')<>30
       OR (SELECT COUNT(*) FROM information_schema.columns
           WHERE table_schema=DATABASE() AND column_name='expire_settled_at'
             AND table_name REGEXP '^points_log_[0-9]$')<>10
       OR (SELECT COUNT(DISTINCT table_name,index_name) FROM information_schema.statistics
           WHERE table_schema=DATABASE() AND table_name REGEXP '^points_log_[0-9]$'
             AND index_name IN ('idx_points_archive_scan','idx_points_archive_member'))<>20 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='归档迁移未完成，请核对十个分表、字段和索引';
    END IF;

    DROP TEMPORARY TABLE IF EXISTS tmp_exp_seed,tmp_exp_book,tmp_exp_move,tmp_exp_result,tmp_exp_run;
    CREATE TEMPORARY TABLE tmp_exp_seed(id BIGINT PRIMARY KEY,m BIGINT,t DATETIME(6),k INT) ENGINE=InnoDB;
    CREATE TEMPORARY TABLE tmp_exp_book(id BIGINT PRIMARY KEY,k INT,a BIGINT,t DATETIME(6),s DATETIME(6),st INT) ENGINE=InnoDB;
    CREATE TEMPORARY TABLE tmp_exp_move(id BIGINT PRIMARY KEY,k INT,a BIGINT,t DATETIME(6),s DATETIME(6),st INT,e BIGINT) ENGINE=InnoDB;
    -- 只保留当前分表的去重和对账结果，用磁盘临时表，同一会员跨扫描页也只处理一次。
    CREATE TEMPORARY TABLE tmp_exp_result(
        m BIGINT PRIMARY KEY,reason VARCHAR(40),balance_before BIGINT,total_before BIGINT,frozen BIGINT,
        carry_before DECIMAL(65,0),book_before DECIMAL(65,0),rows_to_archive INT DEFAULT 0,
        expire_amount DECIMAL(65,0),ledger_frozen DECIMAL(65,0),redeemed DECIMAL(65,0),
        expiry_basis DECIMAL(65,0),expired_before DECIMAL(65,0),balance_after BIGINT,
        live_after DECIMAL(65,0),carry_after DECIMAL(65,0),KEY(reason,m)
    ) ENGINE=InnoDB;
    CREATE TEMPORARY TABLE tmp_exp_run(
        shard_no TINYINT PRIMARY KEY,scanned BIGINT,members BIGINT,handled BIGINT,
        skipped BIGINT,bad_routes BIGINT,archived BIGINT,expired DECIMAL(65,0)
    ) ENGINE=InnoDB;
    SET SESSION innodb_lock_wait_timeout=3;
    SET @ct=v_cutoff,@sz=v_page_size;

    WHILE v_shard<10 DO
        SET @pl=CONCAT('points_log_',v_shard),@wm=CONCAT('wx_member_',v_shard),
            @ar=CONCAT('points_log_archive_',v_shard);
        SET v_after_time='1000-01-01',v_after_id=0,v_shard_scanned=0,v_bad_routes=0;
        DELETE FROM tmp_exp_result;
        scan_pages: LOOP
            DELETE FROM tmp_exp_seed;
            SET @at=v_after_time,@ai=v_after_id;
            SET @q=CONCAT('INSERT INTO tmp_exp_seed SELECT points_log_id,member_id,create_time,points_type FROM ',@pl,
                ' FORCE INDEX(idx_points_archive_scan) WHERE business_id=10 AND sharding_value=',v_shard,
                ' AND deleted=0 AND create_time<? AND (create_time>? OR (create_time=? AND points_log_id>?))',
                ' ORDER BY create_time,points_log_id LIMIT ?');
            PREPARE stmt FROM @q; EXECUTE stmt USING @ct,@at,@at,@ai,@sz; DEALLOCATE PREPARE stmt;
            SELECT COUNT(*) INTO v_scanned FROM tmp_exp_seed;
            IF v_scanned=0 THEN LEAVE scan_pages; END IF;
            SELECT t,id INTO v_next_time,v_next_id FROM tmp_exp_seed ORDER BY t DESC,id DESC LIMIT 1;
            IF v_next_time<v_after_time OR (v_next_time=v_after_time AND v_next_id<=v_after_id) THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='扫描游标未推进，已停止';
            END IF;
            SET v_after_time=v_next_time,v_after_id=v_next_id,v_shard_scanned=v_shard_scanned+v_scanned;
            SELECT v_bad_routes+COUNT(*) INTO v_bad_routes FROM tmp_exp_seed
                WHERE k IN(1,2,3,5,6) AND (m IS NULL OR m<=0 OR MOD(m,10)<>v_shard);
            INSERT IGNORE INTO tmp_exp_result(m,reason) SELECT DISTINCT m,'PENDING' FROM tmp_exp_seed
                WHERE k IN(1,2,3,5,6) AND m>0 AND MOD(m,10)=v_shard;
            member_loop: LOOP
                SELECT MIN(m) INTO v_member FROM tmp_exp_result WHERE reason='PENDING';
                IF v_member IS NULL THEN LEAVE member_loop; END IF;
                DELETE FROM tmp_exp_move;
                DELETE FROM tmp_exp_book;
                -- 先锁单个会员，READ COMMITTED 避免复制账本时给整段明细加共享间隙锁。
                SET TRANSACTION ISOLATION LEVEL READ COMMITTED;
                START TRANSACTION;
                SET @m=v_member,@bal=NULL,@total=NULL,@frozen=NULL;
                SET @q=CONCAT('SELECT member_integral,integral_frozen,freeze_points INTO @bal,@total,@frozen FROM ',@wm,
                    ' WHERE business_id=10 AND sharding_value=',v_shard,' AND deleted=0 AND member_id=? FOR UPDATE');
                PREPARE stmt FROM @q; EXECUTE stmt USING @m; DEALLOCATE PREPARE stmt;
                UPDATE tmp_exp_result SET balance_before=@bal,total_before=@total,frozen=@frozen WHERE m=v_member;
                IF @bal IS NULL THEN
                    UPDATE tmp_exp_result SET reason='CHECK_MEMBER' WHERE m=v_member; COMMIT AND NO CHAIN NO RELEASE; ITERATE member_loop;
                END IF;
                -- 按会员索引读取完整账本，避免只核算流水的一部分。
                SET @q=CONCAT('INSERT INTO tmp_exp_book SELECT points_log_id,points_type,points_change,create_time,',
                    'expire_settled_at,points_log_status FROM ',@pl,' FORCE INDEX(idx_points_archive_member)',
                    ' WHERE business_id=10 AND sharding_value=',v_shard,' AND member_id=? AND deleted=0');
                PREPARE stmt FROM @q; EXECUTE stmt USING @m; DEALLOCATE PREPARE stmt;
                SET @q=CONCAT('SELECT COALESCE(MAX(net_points-expired_without_log_points),0),COALESCE(MAX(archived_count),0)',
                    ' ,COALESCE(MAX(expired_points+expired_without_log_points),0)',
                    ' INTO @carry,@old_count,@archived_expired FROM ',@ar,' WHERE business_id=10 AND member_id=?');
                PREPARE stmt FROM @q; EXECUTE stmt USING @m; DEALLOCATE PREPARE stmt;
                -- 可用账本含归档结转；冻结单独汇总，再核对两部分之和。
                SELECT @carry+COALESCE(SUM(CASE WHEN k<>4 THEN a END),0),
                       COALESCE(SUM(CASE WHEN k=4 THEN a END),0),
                       -COALESCE(SUM(CASE WHEN k=2 THEN a END),0),
                       @archived_expired-COALESCE(SUM(CASE WHEN k=3 THEN a END),0),
                       COALESCE(SUM(CASE WHEN (k=1 AND s IS NULL) OR k=6 THEN a END),0),
                       COALESCE(SUM(CASE WHEN ((k=1 AND s IS NULL) OR k=6) AND t>=v_cutoff THEN a END),0)
                INTO @book,@frozen_book,@redeemed,@expired_before,v_open_credit,v_recent_credit FROM tmp_exp_book;
                UPDATE tmp_exp_result SET carry_before=@carry,book_before=@book,
                    ledger_frozen=@frozen_book,redeemed=@redeemed,expired_before=@expired_before WHERE m=v_member;
                IF @book<0 OR @book>2147483647 OR @frozen_book<0
                     OR @book+@frozen_book>9223372036854775807 OR v_open_credit<@book
                     OR EXISTS(SELECT 1 FROM tmp_exp_book WHERE k IS NULL OR k NOT IN(1,2,3,4,5,6) OR a IS NULL
                     OR (k<>4 AND t IS NULL) OR (k IN(1,4,6) AND a<0)
                     OR (k IN(2,5) AND a>0) OR (k=3 AND a>=0)) THEN
                    UPDATE tmp_exp_result SET reason='CHECK_LEDGER' WHERE m=v_member;
                    COMMIT AND NO CHAIN NO RELEASE; ITERATE member_loop;
                END IF;
                SET @original_balance=@bal,@bal=CAST(@book AS SIGNED),@fixed_frozen=CAST(@frozen_book AS SIGNED);

                -- 先给较新的入账留余额，再按时间倒序给旧入账分配剩余可用积分。
                -- 只有旧获取实际过期扣分。仍有余额的退回从待归档集合移出。
                INSERT INTO tmp_exp_move
                SELECT id,k,a,t,s,st,0 FROM tmp_exp_book WHERE k IN(1,2,3,5,6) AND t<v_cutoff;
                SET v_unallocated=GREATEST(0,@bal-v_recent_credit);
                IF v_unallocated>0 THEN
                    BEGIN
                        DECLARE v_done BOOLEAN DEFAULT FALSE;
                        DECLARE v_credit_id,v_credit_amount,v_allocated BIGINT;
                        DECLARE v_credit_type INT;
                        DECLARE old_credits CURSOR FOR
                            SELECT id,k,a FROM tmp_exp_book
                            WHERE t<v_cutoff AND a>0 AND ((k=1 AND s IS NULL) OR k=6)
                            ORDER BY t DESC,id DESC;
                        DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done=TRUE;
                        OPEN old_credits;
                        WHILE v_unallocated>0 AND NOT v_done DO
                            FETCH old_credits INTO v_credit_id,v_credit_type,v_credit_amount;
                            IF NOT v_done THEN
                                SET v_allocated=LEAST(v_credit_amount,v_unallocated);
                                SET v_unallocated=v_unallocated-v_allocated;
                                IF v_credit_type=1 THEN
                                    UPDATE tmp_exp_move SET e=v_allocated WHERE id=v_credit_id;
                                ELSE
                                    DELETE FROM tmp_exp_move WHERE id=v_credit_id;
                                END IF;
                            END IF;
                        END WHILE;
                        CLOSE old_credits;
                    END;
                END IF;
                SELECT COUNT(*),COALESCE(SUM(IF(k=1,a,0)),0),
                    -COALESCE(SUM(CASE WHEN k=3 THEN a END),0),COALESCE(SUM(IF(st<>3,a,0)),0),
                    COALESCE(SUM(e),0),-COALESCE(SUM(CASE WHEN k IN(2,5) THEN a END),0),
                    COALESCE(SUM(CASE WHEN k=6 THEN a END),0),COALESCE(SUM(a),0),MIN(t),MAX(t),
                    COALESCE(SUM(CASE WHEN k=1 AND s IS NULL THEN a END),0)
                INTO v_count,v_earned,v_legacy,v_display,v_expiry,v_spent,v_refunded,v_net,v_first,v_last,@expiry_basis
                FROM tmp_exp_move;
                IF v_count=0 THEN
                    UPDATE tmp_exp_result SET reason='NO_CHANGE',expire_amount=0 WHERE m=v_member;
                    COMMIT AND NO CHAIN NO RELEASE; ITERATE member_loop;
                END IF;
                IF v_expiry>@bal THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Expiry exceeds available balance'; END IF;
                SET @e=v_expiry,@b=@bal;
                IF v_expiry>0 OR @bal<>@original_balance OR NOT (@frozen<=>@fixed_frozen) THEN
                    SET @q=CONCAT('UPDATE ',@wm,' SET member_integral=?-?,freeze_points=?,',
                        'integral_frozen=IF(?=0,integral_frozen,GREATEST(COALESCE(integral_frozen,0),?)-?),update_time=NOW()',
                        ' WHERE business_id=10 AND sharding_value=',v_shard,' AND deleted=0 AND member_id=? AND member_integral=?');
                    PREPARE stmt FROM @q;
                    EXECUTE stmt USING @b,@e,@fixed_frozen,@e,@e,@e,@m,@original_balance;
                    DEALLOCATE PREPARE stmt;
                END IF;
                SET @n=v_count,@earn=v_earned,@leg=v_legacy,@net=v_net,@disp=v_display,@sp=v_spent,@rf=v_refunded,@f=v_first,@l=v_last;
                SET @q=CONCAT('INSERT INTO ',@ar,' (business_id,member_id,shard_no,archived_count,earned_points,spent_points,',
                    'expired_points,refund_points,other_net_points,net_points,display_net_points,expired_without_log_points,',
                    'first_source_time,last_source_time) VALUES(10,?,',v_shard,',?,?,?,?,?,0,?,?,?,?,?) ON DUPLICATE KEY UPDATE ',
                    'first_source_time=IF(archived_count=0,VALUES(first_source_time),LEAST(first_source_time,VALUES(first_source_time))),',
                    'last_source_time=IF(archived_count=0,VALUES(last_source_time),GREATEST(last_source_time,VALUES(last_source_time))),',
                    'archived_count=archived_count+VALUES(archived_count),earned_points=earned_points+VALUES(earned_points),',
                    'spent_points=spent_points+VALUES(spent_points),refund_points=refund_points+VALUES(refund_points),',
                    'expired_points=expired_points+VALUES(expired_points),net_points=net_points+VALUES(net_points),',
                    'display_net_points=display_net_points+VALUES(display_net_points),',
                    'expired_without_log_points=expired_without_log_points+VALUES(expired_without_log_points)');
                PREPARE stmt FROM @q; EXECUTE stmt USING @m,@n,@earn,@sp,@leg,@rf,@net,@disp,@e,@f,@l; DEALLOCATE PREPARE stmt;
                SET @q=CONCAT('SELECT COUNT(*) INTO @verified FROM ',@ar,' WHERE business_id=10 AND member_id=?',
                    ' AND archived_count=@old_count+@n AND net_points-expired_without_log_points=@carry+@net-@e');
                PREPARE stmt FROM @q; EXECUTE stmt USING @m; DEALLOCATE PREPARE stmt;
                IF @verified<>1 THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Archive verification failed'; END IF;
                SET @q=CONCAT('DELETE p FROM tmp_exp_move x STRAIGHT_JOIN ',@pl,' p ON p.points_log_id=x.id',
                    ' WHERE p.business_id=10 AND p.member_id=? AND p.sharding_value=',v_shard,
                    ' AND p.deleted=0 AND p.points_type=x.k AND p.points_change=x.a AND p.create_time=x.t AND p.create_time<?',
                    ' AND p.points_log_status<=>x.st AND p.expire_settled_at<=>x.s');
                PREPARE stmt FROM @q; EXECUTE stmt USING @m,@ct; SET v_rows=ROW_COUNT(); DEALLOCATE PREPARE stmt;
                IF v_rows<>v_count THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Source changed; rerun the script'; END IF;
                -- 重新读取会员余额、剩余在线流水及归档结转。任何一项不符就回滚本会员。
                SET @balance_after=NULL,@total_after=NULL,@frozen_after=NULL;
                SET @q=CONCAT('SELECT member_integral,integral_frozen,freeze_points INTO @balance_after,@total_after,@frozen_after FROM ',@wm,
                    ' WHERE business_id=10 AND sharding_value=',v_shard,' AND deleted=0 AND member_id=?');
                PREPARE stmt FROM @q; EXECUTE stmt USING @m; DEALLOCATE PREPARE stmt;
                SET @q=CONCAT('SELECT COALESCE(SUM(CASE WHEN points_type<>4 THEN points_change END),0),',
                    'COALESCE(SUM(CASE WHEN points_type=4 THEN points_change END),0) INTO @live_after,@live_frozen_after FROM ',@pl,
                    ' FORCE INDEX(idx_points_archive_member) WHERE business_id=10 AND sharding_value=',v_shard,
                    ' AND member_id=? AND deleted=0');
                PREPARE stmt FROM @q; EXECUTE stmt USING @m; DEALLOCATE PREPARE stmt;
                SET @q=CONCAT('SELECT COALESCE(MAX(net_points-expired_without_log_points),0) INTO @carry_after FROM ',
                    @ar,' WHERE business_id=10 AND member_id=?');
                PREPARE stmt FROM @q; EXECUTE stmt USING @m; DEALLOCATE PREPARE stmt;
                IF @balance_after IS NULL OR @balance_after<>@bal-v_expiry OR NOT (@total_after<=>IF(v_expiry=0,@total,GREATEST(0,@total-v_expiry)))
                   OR NOT (@frozen_after<=>@fixed_frozen) OR @frozen_after<>@live_frozen_after
                   OR @balance_after<>@live_after+@carry_after THEN
                    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='Post-cleanup reconciliation failed; member rolled back';
                END IF;
                UPDATE tmp_exp_result SET reason='APPLIED',rows_to_archive=v_count,
                    expiry_basis=@expiry_basis,expire_amount=v_expiry,balance_after=@balance_after,
                    live_after=@live_after,carry_after=@carry_after WHERE m=v_member;
                COMMIT AND NO CHAIN NO RELEASE;
            END LOOP;
            IF v_scanned<v_page_size THEN LEAVE scan_pages; END IF;
        END LOOP;

        INSERT INTO tmp_exp_run
        SELECT v_shard,v_shard_scanned,COUNT(*),COALESCE(SUM(reason='APPLIED'),0),
               COALESCE(SUM(reason IN('CHECK_MEMBER','CHECK_LEDGER')),0),
               v_bad_routes,COALESCE(SUM(rows_to_archive),0),COALESCE(SUM(expire_amount),0)
        FROM tmp_exp_result;
        -- 一个会员一行。汇总口径 = 在线积分净额 + 归档结转，冻结与可用都计入。
        SELECT m AS 会员ID,v_shard AS 分表,total_before AS 当前累计积分,
               balance_before AS 当前可用积分,frozen AS 当前冻结积分,
               CAST(balance_before AS DECIMAL(65,0))+COALESCE(frozen,0) AS 当前账户汇总,
               redeemed AS 在线兑换消耗积分,expired_before AS 历史已扣过期积分,
               expiry_basis AS 待过期旧获取积分,expiry_basis-expire_amount AS 已抵扣旧积分,
               expire_amount AS 实际扣减过期积分,
               book_before+ledger_frozen AS 清理前流水汇总,
               CAST(balance_before AS DECIMAL(65,0))+COALESCE(frozen,0)-book_before-ledger_frozen AS 清理前对账差额,
               IF(balance_after IS NULL,NULL,book_before-balance_before) AS 可用修复差额,
               IF(balance_after IS NULL,NULL,ledger_frozen-COALESCE(frozen,0)) AS 冻结修复差额,
               balance_after AS 实际清理后可用积分,IF(balance_after IS NULL,NULL,ledger_frozen) AS 清理后冻结积分,
               balance_after+ledger_frozen AS 清理后账户汇总,
               live_after+carry_after+ledger_frozen AS 清理后流水汇总,
               balance_after-live_after-carry_after AS 清理后对账差额,
               rows_to_archive AS 归档条数,reason AS 处理状态
        FROM tmp_exp_result ORDER BY m;

        SET v_shard=v_shard+1;
    END WHILE;

    SELECT shard_no AS 分表,v_cutoff AS 截止时间,scanned AS 扫描行数,members AS 候选会员,
           handled AS 实际处理会员,skipped AS 跳过待核查会员,bad_routes AS 错分表或缺会员ID流水,
           archived AS 实际归档条数,expired AS 实际扣减积分
    FROM tmp_exp_run ORDER BY shard_no;

    DROP TEMPORARY TABLE tmp_exp_seed,tmp_exp_book,tmp_exp_move,tmp_exp_result,tmp_exp_run;
    SET SESSION innodb_lock_wait_timeout=v_wait;
END$$
DELIMITER ;

-- 直接执行整份脚本，自动跑完 0～9 号分表。
CALL run_points_expiry_all_shards();
DROP PROCEDURE run_points_expiry_all_shards;
