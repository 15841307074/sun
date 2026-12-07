package com.htyoudao.youdao.module.system.service.storeadvertisement;

import com.baomidou.dynamic.datasource.toolkit.DynamicDataSourceContextHolder;
import com.baomidou.mybatisplus.core.toolkit.Wrappers;
import com.htyoudao.youdao.framework.common.util.json.JsonUtils;
import com.htyoudao.youdao.framework.context.BusinessContextHolder;
import com.htyoudao.youdao.framework.datapermission.core.util.DataPermissionUtils;
import com.htyoudao.youdao.module.system.controller.app.store.vo.StoreAdvertisementEffectiveRespVO;
import com.htyoudao.youdao.module.system.dal.dataobject.store.SystemStoreInfoDO;
import com.htyoudao.youdao.module.system.dal.dataobject.storeadvertisement.StoreAdvertisementRefreshDO;
import com.htyoudao.youdao.module.system.dal.mysql.store.SystemStoreInfoMapper;
import com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement.StoreAdvertisementMapper;
import com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement.StoreAdvertisementRefreshMapper;
import jakarta.annotation.Resource;
import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
import org.redisson.api.RedissonClient;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.data.redis.core.script.DefaultRedisScript;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.scheduling.concurrent.ThreadPoolTaskExecutor;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionSynchronization;
import org.springframework.transaction.support.TransactionSynchronizationManager;
import org.springframework.transaction.support.TransactionTemplate;

import java.time.LocalDateTime;
import java.util.*;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.Future;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.Semaphore;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicBoolean;

@Slf4j
@Service
@RequiredArgsConstructor
public class StoreAdvertisementCacheService {
    private static final int BATCH_SIZE = 200;
    private static final long DEVICE_WAIT_MILLIS = 50;
    private static final int VERSION_WIDTH = 20;
    private static final long CACHE_MILLIS = 300_000;
    private static final DefaultRedisScript<Long> WRITE = new DefaultRedisScript<>("""
            for i = 1, #ARGV, 2 do
                local current = redis.call('HGET', KEYS[1], ARGV[i])
                if not current or string.sub(current, 1, 20) <= string.sub(ARGV[i + 1], 1, 20) then
                    redis.call('HSET', KEYS[1], ARGV[i], ARGV[i + 1])
                end
            end
            redis.call('EXPIRE', KEYS[1], 604800)
            return 1
            """, Long.class);

    private final StoreAdvertisementMapper mapper;
    private final StoreAdvertisementRefreshMapper jobs;
    private final SystemStoreInfoMapper stores;
    private final RedissonClient redisson;
    private final StringRedisTemplate redis;
    private final PlatformTransactionManager transactionManager;
    private final AtomicBoolean draining = new AtomicBoolean();
    private final Semaphore fallback = new Semaphore(2);

    @Resource(name = "storeAdvertisementExecutor")
    private ThreadPoolTaskExecutor executor;

    @Resource(name = "storeAdvertisementReadExecutor")
    private ThreadPoolTaskExecutor readExecutor;

    @Value("${system.store.advertisement.enabled:false}")
    private boolean enabled;

    /** 返回广告模块是否已启用。 */
    public boolean isEnabled() {
        return enabled;
    }

    /** 广告机取图限时等待，繁忙或超时时返回空结果。 */
    public StoreAdvertisementEffectiveRespVO getForDevice(Long businessId, long storeId) {
        if (!enabled || businessId == null) {
            return null;
        }
        String source = DynamicDataSourceContextHolder.peek();
        Future<StoreAdvertisementEffectiveRespVO> future;
        try {
            future = readExecutor.submit(() -> loadForDevice(businessId, storeId, source));
        } catch (RejectedExecutionException ex) {
            return null;
        }
        try {
            return future.get(DEVICE_WAIT_MILLIS, TimeUnit.MILLISECONDS);
        } catch (TimeoutException ex) {
            future.cancel(true);
        } catch (InterruptedException ex) {
            future.cancel(true);
            Thread.currentThread().interrupt();
        } catch (ExecutionException ex) {
            log.debug("广告机取图失败，项目={}", businessId, ex);
        }
        return null;
    }

    /** 在线程切换后沿用本次请求的数据源和项目。 */
    private StoreAdvertisementEffectiveRespVO loadForDevice(long businessId, long storeId, String source) {
        Long previousBusiness = BusinessContextHolder.getBusinessId();
        if (source != null) {
            DynamicDataSourceContextHolder.push(source);
        }
        BusinessContextHolder.setBusinessId(businessId);
        try {
            return getAll(businessId, List.of(storeId)).get(storeId);
        } finally {
            BusinessContextHolder.setBusinessId(previousBusiness);
            if (source != null) {
                DynamicDataSourceContextHolder.poll();
            }
        }
    }

    /** 批量读取门店生效图，缓存失效时使用受限查库。 */
    private Map<Long, StoreAdvertisementEffectiveRespVO> getAll(Long businessId, Collection<Long> storeIds) {
        if (!enabled || businessId == null || storeIds.isEmpty()) {
            return Map.of();
        }
        Map<Long, StoreAdvertisementEffectiveRespVO> result = new HashMap<>();
        List<Long> ids = storeIds.stream().filter(Objects::nonNull).distinct().toList();
        for (int from = 0; from < ids.size() && !Thread.currentThread().isInterrupted(); from += BATCH_SIZE) {
            List<Long> batch = ids.subList(from, Math.min(from + BATCH_SIZE, ids.size()));
            readBatch(businessId, batch, result);
        }
        return result;
    }

    /** 读取一批缓存，异常时保留已命中数据。 */
    private void readBatch(long businessId, List<Long> ids, Map<Long, StoreAdvertisementEffectiveRespVO> result) {
        List<Long> missing = new ArrayList<>(ids);
        try {
            List<Object> fields = ids.stream().map(id -> (Object) id.toString()).toList();
            List<Object> values = redis.opsForHash().multiGet(key(businessId), fields);
            long now = System.currentTimeMillis();
            if (values != null) {
                missing.clear();
                for (int i = 0; i < ids.size(); i++) {
                    Object value = i < values.size() ? values.get(i) : null;
                    Cached cached = decode(value);
                    if (cached == null || cached.expiresAt() <= now) {
                        missing.add(ids.get(i));
                    } else if (cached.ad() != null) {
                        result.put(ids.get(i), cached.ad());
                    }
                }
            }
        } catch (RuntimeException ex) {
            log.debug("门店广告图缓存读取失败，项目={}", businessId, ex);
            missing = ids;
        }
        if (missing.isEmpty() || Thread.currentThread().isInterrupted() || !fallback.tryAcquire()) {
            return;
        }
        try {
            long version = mapper.selectVersion(businessId);
            Map<Long, StoreAdvertisementEffectiveRespVO> fresh = load(businessId, missing, version);
            result.putAll(fresh);
            write(businessId, missing, version, fresh);
        } catch (RuntimeException ex) {
            log.debug("门店广告图批量回源失败，项目={}", businessId, ex);
        } finally {
            fallback.release();
        }
    }

    /** 在当前业务事务内登记缓存刷新任务。 */
    public long enqueue(long businessId, boolean allStores, Collection<Long> storeIds) {
        StoreAdvertisementRefreshDO job = new StoreAdvertisementRefreshDO();
        job.setBusinessId(businessId);
        job.setAllStores(allStores);
        job.setStoreIds(allStores ? null : JsonUtils.toJsonString(storeIds.stream().distinct().sorted().toList()));
        job.setCursorStoreId(0L);
        job.setStatus("PENDING");
        job.setAttempts(0);
        job.setNextAt(LocalDateTime.now());
        jobs.insert(job);
        afterCommit(this::scheduleDrain);
        return job.getId();
    }

    /** 门店资料提交后单独刷新广告，失败不影响门店主流程。 */
    public void onStoresChanged(Long businessId, Collection<Long> storeIds) {
        if (!enabled || businessId == null || storeIds.isEmpty()) {
            return;
        }
        List<Long> ids = List.copyOf(storeIds);
        afterCommit(() -> {
            try {
                executor.execute(() -> {
                    try {
                        for (int index = 0; index < ids.size(); index += BATCH_SIZE) {
                            List<Long> batch = ids.subList(index, Math.min(index + BATCH_SIZE, ids.size()));
                            new TransactionTemplate(transactionManager).executeWithoutResult(status -> {
                                if (mapper.lockDefaultId(businessId) != null) {
                                    enqueue(businessId, false, batch);
                                }
                            });
                        }
                    } catch (RuntimeException ex) {
                        log.warn("登记门店广告刷新失败，项目={}", businessId, ex);
                    }
                });
            } catch (RejectedExecutionException ex) {
                log.debug("门店广告刷新队列已满，等待缓存过期回源，项目={}", businessId);
            }
        });
    }

    /** 周期恢复未完成的刷新任务。 */
    @Scheduled(fixedDelay = 5000)
    public void scheduleDrain() {
        if (!enabled || !draining.compareAndSet(false, true)) {
            return;
        }
        try {
            executor.execute(() -> {
                try {
                    drain();
                } catch (RuntimeException ex) {
                    log.warn("门店广告刷新任务扫描失败", ex);
                } finally {
                    draining.set(false);
                }
            });
        } catch (RejectedExecutionException ex) {
            draining.set(false);
        }
    }

    /** 每轮限制任务数和批次数，释放数据库连接后再访问 Redis。 */
    private void drain() {
        List<StoreAdvertisementRefreshDO> due = jobs.selectList(Wrappers.<StoreAdvertisementRefreshDO>lambdaQuery()
                .in(StoreAdvertisementRefreshDO::getStatus, "PENDING", "RETRYING")
                .le(StoreAdvertisementRefreshDO::getNextAt, LocalDateTime.now())
                .orderByAsc(StoreAdvertisementRefreshDO::getNextAt, StoreAdvertisementRefreshDO::getId).last("LIMIT 12"));
        for (StoreAdvertisementRefreshDO candidate : due) {
            var lock = redisson.getLock(key(candidate.getBusinessId()) + ":refresh");
            if (!lock.tryLock()) {
                continue;
            }
            try {
                StoreAdvertisementRefreshDO job = jobs.selectById(candidate.getId());
                if (job != null && !"DONE".equals(job.getStatus()) && !job.getNextAt().isAfter(LocalDateTime.now())) {
                    process(job);
                }
            } catch (RuntimeException ex) {
                int attempts = candidate.getAttempts() + 1;
                jobs.update(null, Wrappers.<StoreAdvertisementRefreshDO>lambdaUpdate()
                        .eq(StoreAdvertisementRefreshDO::getId, candidate.getId())
                        .ne(StoreAdvertisementRefreshDO::getStatus, "DONE")
                        .set(StoreAdvertisementRefreshDO::getStatus, "RETRYING")
                        .set(StoreAdvertisementRefreshDO::getAttempts, attempts)
                        .set(StoreAdvertisementRefreshDO::getNextAt, LocalDateTime.now().plusSeconds(Math.min(300, 5L * attempts))));
                log.warn("门店广告刷新待重试，任务={}", candidate.getId(), ex);
            } finally {
                lock.unlock();
            }
        }
    }

    /** 处理受影响门店的一批数据，成功写缓存后推进游标。 */
    private void process(StoreAdvertisementRefreshDO job) {
        long businessId = job.getBusinessId();
        List<Long> ids = Boolean.TRUE.equals(job.getAllStores())
                ? DataPermissionUtils.executeIgnore(() -> stores.selectList(Wrappers.<SystemStoreInfoDO>lambdaQuery()
                        .select(SystemStoreInfoDO::getStoreId).eq(SystemStoreInfoDO::getBusinessId, businessId)
                        .gt(SystemStoreInfoDO::getStoreId, job.getCursorStoreId()).orderByAsc(SystemStoreInfoDO::getStoreId)
                        .last("LIMIT " + BATCH_SIZE)).stream().map(SystemStoreInfoDO::getStoreId).toList())
                : JsonUtils.parseArray(job.getStoreIds(), Long.class).stream()
                        .filter(id -> id > job.getCursorStoreId()).limit(BATCH_SIZE).toList();
        if (!ids.isEmpty()) {
            long version = mapper.selectVersion(businessId);
            write(businessId, ids, version, load(businessId, ids, version));
            job.setCursorStoreId(ids.get(ids.size() - 1));
        }
        job.setStatus(ids.size() < BATCH_SIZE ? "DONE" : "PENDING");
        job.setAttempts(0);
        job.setNextAt(LocalDateTime.now());
        jobs.updateById(job);
    }

    /** 从数据库计算同一批门店的最终展示结果。 */
    private Map<Long, StoreAdvertisementEffectiveRespVO> load(long businessId, List<Long> ids, long version) {
        Map<Long, StoreAdvertisementEffectiveRespVO> result = new HashMap<>();
        List<StoreAdvertisementMapper.EffectiveRow> rows =
                DataPermissionUtils.executeIgnore(() -> mapper.selectEffective(businessId, ids));
        for (var row : rows) {
            result.put(row.getStoreId(), new StoreAdvertisementEffectiveRespVO(row.getAdId().toString(),
                    row.getImageUrl(), row.getType(), row.getQrCodeUrl(), row.getLastPublishedAt(),
                    Boolean.TRUE.equals(row.getDefaultFlag()), Long.toString(version)));
        }
        return result;
    }

    /** 对比版本后批量写入，防止迟到请求覆盖更新结果。 */
    private void write(long businessId, List<Long> ids, long version, Map<Long, StoreAdvertisementEffectiveRespVO> values) {
        long expiresAt = System.currentTimeMillis() + CACHE_MILLIS;
        String prefix = String.format(Locale.ROOT, "%020d", version);
        List<String> args = new ArrayList<>(ids.size() * 2);
        for (Long id : ids) {
            args.add(id.toString());
            args.add(prefix + JsonUtils.toJsonString(new Cached(expiresAt, values.get(id))));
        }
        redis.execute(WRITE, List.of(key(businessId)), args.toArray(String[]::new));
    }

    /** 解析缓存快照，损坏数据按未命中处理。 */
    private Cached decode(Object value) {
        if (value instanceof String entry && entry.length() > VERSION_WIDTH) {
            try {
                return JsonUtils.parseObject(entry.substring(VERSION_WIDTH), Cached.class);
            } catch (RuntimeException ex) {
                log.debug("门店广告缓存值无法解析，将重新读取", ex);
            }
        }
        return null;
    }

    /** 每项目单独存放缓存。 */
    private String key(long businessId) {
        return "{store:advertisement:" + businessId + "}:data";
    }

    /** 事务提交后执行刷新通知。 */
    private void afterCommit(Runnable action) {
        if (!TransactionSynchronizationManager.isSynchronizationActive()) {
            action.run();
            return;
        }
        TransactionSynchronizationManager.registerSynchronization(new TransactionSynchronization() {
            @Override
            public void afterCommit() {
                action.run();
            }
        });
    }

    private record Cached(long expiresAt, StoreAdvertisementEffectiveRespVO ad) {}
}
