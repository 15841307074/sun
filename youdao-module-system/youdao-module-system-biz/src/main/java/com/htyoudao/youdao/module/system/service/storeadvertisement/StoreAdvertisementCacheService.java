package com.htyoudao.youdao.module.system.service.storeadvertisement;

import com.baomidou.dynamic.datasource.toolkit.DynamicDataSourceContextHolder;
import com.baomidou.mybatisplus.core.toolkit.Wrappers;
import com.htyoudao.youdao.framework.common.util.json.JsonUtils;
import com.htyoudao.youdao.framework.context.BusinessContextHolder;
import com.htyoudao.youdao.framework.datapermission.core.util.DataPermissionUtils;
import com.htyoudao.youdao.module.system.controller.app.store.vo.StoreAdvertisementEffectiveRespVO;
import com.htyoudao.youdao.module.system.dal.dataobject.storeadvertisement.StoreAdvertisementRefreshDO;
import com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement.StoreAdvertisementMapper;
import com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement.StoreAdvertisementRefreshMapper;
import jakarta.annotation.Resource;
import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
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
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicBoolean;

@Slf4j
@Service
@RequiredArgsConstructor
public class StoreAdvertisementCacheService {
    private static final int PENDING = 0;
    private static final int RETRYING = 1;
    private static final int DONE = 2;
    private static final int MAX_TARGETED_STORES = 200;
    private static final long DEVICE_WAIT_MILLIS = 150;
    private static final int VERSION_WIDTH = 20;
    private static final long CACHE_MILLIS = 300_000;
    // write-version 防止回填过期结果，all-version 仅在项目范围失效时推进。
    private static final DefaultRedisScript<Long> INVALIDATE = new DefaultRedisScript<>("""
            local version = ARGV[1]
            local newest = redis.call('HGET', KEYS[1], 'write-version')
            if not newest or newest < version then
                redis.call('HSET', KEYS[1], 'write-version', version)
            end
            if ARGV[2] == '1' then
                local all = redis.call('HGET', KEYS[1], 'all-version')
                if not all or all < version then
                    redis.call('HSET', KEYS[1], 'all-version', version)
                end
            else
                for i = 3, #ARGV do
                    local entry = redis.call('HGET', KEYS[1], ARGV[i])
                    if entry and string.sub(entry, 1, 20) < version then
                        redis.call('HDEL', KEYS[1], ARGV[i])
                    end
                end
            end
            redis.call('EXPIRE', KEYS[1], 604800)
            return 1
            """, Long.class);
    private static final DefaultRedisScript<Long> WRITE = new DefaultRedisScript<>("""
            local version = string.sub(ARGV[2], 1, 20)
            local newest = redis.call('HGET', KEYS[1], 'write-version')
            if newest and version < newest then
                return 0
            end
            local current = redis.call('HGET', KEYS[1], ARGV[1])
            if current and version < string.sub(current, 1, 20) then
                return 0
            end
            redis.call('HSET', KEYS[1], ARGV[1], ARGV[2])
            redis.call('EXPIRE', KEYS[1], 604800)
            return 1
            """, Long.class);

    private final StoreAdvertisementMapper mapper;
    private final StoreAdvertisementRefreshMapper jobs;
    private final StringRedisTemplate redis;
    private final PlatformTransactionManager transactionManager;
    private final AtomicBoolean draining = new AtomicBoolean();

    @Resource(name = "storeAdvertisementExecutor")
    private ThreadPoolTaskExecutor executor;

    @Resource(name = "storeAdvertisementReadExecutor")
    private ThreadPoolTaskExecutor readExecutor;

    /** 广告机取图限时等待，繁忙或超时时返回空结果。 */
    public StoreAdvertisementEffectiveRespVO getForDevice(Long businessId, long storeId) {
        if (businessId == null) {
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
            return read(businessId, storeId);
        } finally {
            BusinessContextHolder.setBusinessId(previousBusiness);
            if (source != null) {
                DynamicDataSourceContextHolder.poll();
            }
        }
    }

    /** 按项目版本读取单店缓存，失效时只查询来访门店。 */
    private StoreAdvertisementEffectiveRespVO read(long businessId, long storeId) {
        String key = key(businessId);
        String field = Long.toString(storeId);
        boolean redisAvailable = true;
        try {
            List<Object> values = redis.opsForHash().multiGet(key, List.of("all-version", field));
            if (values != null && values.get(1) instanceof String entry && entry.length() > VERSION_WIDTH) {
                String allVersion = (String) values.get(0);
                if (allVersion == null || entry.substring(0, VERSION_WIDTH).compareTo(allVersion) >= 0) {
                    Cached cached = decode(entry);
                    if (cached != null && cached.expiresAt() > System.currentTimeMillis()) {
                        return cached.ad();
                    }
                }
            }
        } catch (RuntimeException ex) {
            log.debug("门店广告图缓存读取失败，项目={}", businessId, ex);
            redisAvailable = false;
        }
        if (Thread.currentThread().isInterrupted()) {
            return null;
        }
        long version = mapper.selectVersion(businessId);
        List<StoreAdvertisementMapper.EffectiveRow> rows =
                DataPermissionUtils.executeIgnore(() -> mapper.selectEffective(businessId, List.of(storeId)));
        StoreAdvertisementEffectiveRespVO ad = rows.isEmpty() ? null : response(rows.get(0), version);
        if (!redisAvailable || Thread.currentThread().isInterrupted()) {
            return ad;
        }
        String entry = versionPrefix(version) + JsonUtils.toJsonString(new Cached(System.currentTimeMillis() + CACHE_MILLIS, ad));
        try {
            return Long.valueOf(0).equals(redis.execute(WRITE, List.of(key), field, entry)) ? null : ad;
        } catch (RuntimeException ex) {
            log.debug("门店广告图缓存回填失败，项目={}", businessId, ex);
            return ad;
        }
    }

    /** 在当前业务事务内登记缓存刷新任务。 */
    public long enqueue(long businessId, boolean allStores, Collection<Long> storeIds) {
        StoreAdvertisementRefreshDO job = new StoreAdvertisementRefreshDO();
        job.setBusinessId(businessId);
        job.setAllStores(allStores);
        job.setStoreIds(allStores ? null : JsonUtils.toJsonString(storeIds.stream().distinct().sorted().toList()));
        job.setCursorStoreId(0L);
        job.setStatus(PENDING);
        job.setAttempts(0);
        job.setNextAt(LocalDateTime.now());
        jobs.insert(job);
        return job.getId();
    }

    /** 广告保存事务提交后，直接让对应缓存失效。 */
    public void refreshNow(long businessId, String version) {
        if (version == null) {
            return;
        }
        try {
            StoreAdvertisementRefreshDO job = jobs.selectById(Long.valueOf(version));
            if (job != null && Objects.equals(job.getBusinessId(), businessId) && job.getStatus() != DONE) {
                invalidate(job);
            }
        } catch (RuntimeException ex) {
            log.warn("门店广告缓存失效待重试，项目={}，版本={}", businessId, version, ex);
        }
    }

    /** 门店资料提交后单独刷新广告，失败不影响门店主流程。 */
    public void onStoresChanged(Long businessId, Collection<Long> storeIds) {
        if (businessId == null || storeIds.isEmpty()) {
            return;
        }
        List<Long> ids = List.copyOf(storeIds);
        String source = DynamicDataSourceContextHolder.peek();
        afterCommit(() -> {
            try {
                executor.execute(() -> {
                    if (source != null) {
                        DynamicDataSourceContextHolder.push(source);
                    }
                    try {
                        Long version = new TransactionTemplate(transactionManager).execute(status ->
                                mapper.lockDefaultId(businessId) == null ? null : enqueue(businessId, false, ids));
                        if (version != null) {
                            refreshNow(businessId, version.toString());
                        }
                    } catch (RuntimeException ex) {
                        log.warn("登记门店广告刷新失败，项目={}", businessId, ex);
                    } finally {
                        if (source != null) {
                            DynamicDataSourceContextHolder.poll();
                        }
                    }
                });
            } catch (RejectedExecutionException ex) {
                log.debug("门店广告刷新队列已满，等待缓存过期回源，项目={}", businessId);
            }
        });
    }

    /** 仅补偿未完成的缓存失效操作。 */
    @Scheduled(fixedDelay = 5000)
    public void scheduleDrain() {
        if (!draining.compareAndSet(false, true)) {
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

    /** 每轮最多补偿 12 条任务，避免异常时集中重试。 */
    private void drain() {
        List<StoreAdvertisementRefreshDO> due = jobs.selectList(Wrappers.<StoreAdvertisementRefreshDO>lambdaQuery()
                .in(StoreAdvertisementRefreshDO::getStatus, PENDING, RETRYING)
                .le(StoreAdvertisementRefreshDO::getNextAt, LocalDateTime.now())
                .orderByAsc(StoreAdvertisementRefreshDO::getNextAt, StoreAdvertisementRefreshDO::getId).last("LIMIT 12"));
        for (StoreAdvertisementRefreshDO candidate : due) {
            try {
                invalidate(candidate);
            } catch (RuntimeException ex) {
                int attempts = candidate.getAttempts() + 1;
                jobs.update(null, Wrappers.<StoreAdvertisementRefreshDO>lambdaUpdate()
                        .eq(StoreAdvertisementRefreshDO::getId, candidate.getId())
                        .ne(StoreAdvertisementRefreshDO::getStatus, DONE)
                        .set(StoreAdvertisementRefreshDO::getStatus, RETRYING)
                        .set(StoreAdvertisementRefreshDO::getAttempts, attempts)
                        .set(StoreAdvertisementRefreshDO::getNextAt, LocalDateTime.now().plusSeconds(Math.min(300, 5L * attempts))));
                log.warn("门店广告刷新待重试，任务={}", candidate.getId(), ex);
            }
        }
    }

    /** 少量门店删除指定缓存，大范围只推进项目版本，不逐店查库。 */
    private void invalidate(StoreAdvertisementRefreshDO job) {
        List<Long> ids = Boolean.TRUE.equals(job.getAllStores())
                ? List.of() : JsonUtils.parseArray(job.getStoreIds(), Long.class);
        boolean all = Boolean.TRUE.equals(job.getAllStores()) || ids.size() > MAX_TARGETED_STORES;
        List<String> args = new ArrayList<>();
        args.add(versionPrefix(job.getId()));
        args.add(all ? "1" : "0");
        if (!all) {
            ids.forEach(id -> args.add(id.toString()));
        }
        if (!Long.valueOf(1).equals(redis.execute(INVALIDATE, List.of(key(job.getBusinessId())), args.toArray(Object[]::new)))) {
            throw new IllegalStateException("门店广告缓存失效未确认");
        }
        jobs.update(null, Wrappers.<StoreAdvertisementRefreshDO>lambdaUpdate()
                .eq(StoreAdvertisementRefreshDO::getId, job.getId())
                .ne(StoreAdvertisementRefreshDO::getStatus, DONE)
                .set(StoreAdvertisementRefreshDO::getStatus, DONE)
                .set(StoreAdvertisementRefreshDO::getAttempts, 0)
                .set(StoreAdvertisementRefreshDO::getNextAt, LocalDateTime.now()));
    }

    /** 转换门店的生效广告记录。 */
    private StoreAdvertisementEffectiveRespVO response(StoreAdvertisementMapper.EffectiveRow row, long version) {
        return new StoreAdvertisementEffectiveRespVO(row.getAdId().toString(), row.getImageUrl(), row.getType(),
                row.getLastPublishedAt(), Boolean.TRUE.equals(row.getDefaultFlag()) ? 1 : 0, Long.toString(version));
    }

    /** 定长版本在 Redis 中按文本比较，避免大整数丢失精度。 */
    private String versionPrefix(long version) {
        return String.format(Locale.ROOT, "%020d", version);
    }

    /** 解析缓存快照，损坏数据按未命中处理。 */
    private Cached decode(String entry) {
        try {
            return JsonUtils.parseObject(entry.substring(VERSION_WIDTH), Cached.class);
        } catch (RuntimeException ex) {
            log.debug("门店广告缓存值无法解析，将重新读取", ex);
            return null;
        }
    }

    /** 按项目保存缓存及失效版本。 */
    private String key(long businessId) {
        return "{store:advertisement:" + businessId + "}:data:v3";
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
