package com.htyoudao.youdao.module.system.service.storeadvertisement;

import com.baomidou.mybatisplus.core.MybatisConfiguration;
import com.baomidou.mybatisplus.core.metadata.TableInfoHelper;
import com.htyoudao.youdao.framework.common.util.json.JsonUtils;
import com.htyoudao.youdao.module.system.controller.app.store.vo.StoreAdvertisementEffectiveRespVO;
import com.htyoudao.youdao.module.system.dal.dataobject.storeadvertisement.StoreAdvertisementRefreshDO;
import com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement.StoreAdvertisementMapper;
import com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement.StoreAdvertisementRefreshMapper;
import org.apache.ibatis.builder.MapperBuilderAssistant;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.Test;
import org.springframework.data.redis.core.HashOperations;
import org.springframework.data.redis.core.script.RedisScript;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.transaction.PlatformTransactionManager;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.stream.LongStream;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.mockito.Mockito.*;

class StoreAdvertisementCacheServiceTest {
    private final StoreAdvertisementMapper mapper = mock(StoreAdvertisementMapper.class);
    private final StoreAdvertisementRefreshMapper jobs = mock(StoreAdvertisementRefreshMapper.class);
    private final StringRedisTemplate redis = mock(StringRedisTemplate.class);
    private final StoreAdvertisementCacheService cache = new StoreAdvertisementCacheService(
            mapper, jobs, redis, mock(PlatformTransactionManager.class));

    @BeforeAll
    static void initMapperMetadata() {
        TableInfoHelper.initTableInfo(new MapperBuilderAssistant(new MybatisConfiguration(), "advertisement-refresh"),
                StoreAdvertisementRefreshDO.class);
    }

    /** 缺少项目时不读取缓存和数据库。 */
    @Test
    void missingBusinessSkipsExecutor() {
        assertNull(cache.getForDevice(null, 1L));
        verifyNoInteractions(redis, mapper);
    }

    /** 单门店保存时直接写入该店最新生效广告。 */
    @Test
    @SuppressWarnings("unchecked")
    void singleStoreRefreshesItsCacheOnSave() {
        when(jobs.selectById(42L)).thenReturn(job(false, "[1001]"));
        var key = List.of("{store:advertisement:10}:data:v3");
        when(mapper.selectVersion(10L)).thenReturn(42L);
        when(mapper.selectEffective(10L, List.of(1001L))).thenReturn(List.of(newImage()));
        when(redis.execute(any(RedisScript.class), eq(key), eq("00000000000000000042"), eq("0"), eq("1001"),
                argThat(entry -> entry.toString().startsWith("00000000000000000042")
                        && entry.toString().contains("new.png"))))
                .thenReturn(1L);

        cache.refreshNow(10L, "42");

        verify(mapper).selectEffective(10L, List.of(1001L));
        verify(jobs).update(isNull(), any());
    }

    /** 全项目刷新写完所有批次后才推进项目版本。 */
    @Test
    @SuppressWarnings("unchecked")
    void allStoresRefreshInConsecutiveBatches() {
        when(jobs.selectById(42L)).thenReturn(job(true, null));
        var key = List.of("{store:advertisement:10}:data:v3");
        List<Long> storeIds = LongStream.rangeClosed(1001, 2805).boxed().toList();
        when(mapper.selectProjectStoreIds(10L)).thenReturn(storeIds);
        when(mapper.selectVersion(10L)).thenReturn(42L);
        when(mapper.selectEffective(eq(10L), anyCollection())).thenAnswer(call ->
                call.<List<Long>>getArgument(1).stream().map(id -> {
                    var row = newImage();
                    row.setStoreId(id);
                    return row;
                }).toList());
        List<Long> cachedStores = new ArrayList<>();
        List<Integer> batchSizes = new ArrayList<>();
        List<String> projectFlags = new ArrayList<>();
        when(redis.execute(any(RedisScript.class), eq(key), any(Object[].class))).thenAnswer(call -> {
            Object[] args = (Object[]) call.getRawArguments()[2];
            projectFlags.add(args[1].toString());
            batchSizes.add((args.length - 2) / 2);
            for (int i = 2; i < args.length; i += 2) {
                cachedStores.add(Long.valueOf(args[i].toString()));
                assertTrue(args[i + 1].toString().contains("new.png"));
            }
            return 1L;
        });

        cache.refreshNow(10L, "42");

        assertEquals(storeIds, cachedStores);
        assertEquals(List.of(200, 200, 200, 200, 200, 200, 200, 200, 200, 5), batchSizes);
        assertEquals(List.of("0", "0", "0", "0", "0", "0", "0", "0", "0", "1"), projectFlags);
        verify(jobs).update(isNull(), any());
    }

    /** 空项目仍推进版本，缓存失败则保留任务等待重试。 */
    @Test
    @SuppressWarnings("unchecked")
    void emptyProjectKeepsTaskOnRedisFailure() {
        when(jobs.selectById(42L)).thenReturn(job(true, null));
        var key = List.of("{store:advertisement:10}:data:v3");
        when(redis.execute(any(RedisScript.class), eq(key), eq("00000000000000000042"), eq("1")))
                .thenReturn(null, 1L);

        cache.refreshNow(10L, "42");
        verify(jobs, never()).update(isNull(), any());
        cache.refreshNow(10L, "42");

        verify(redis, times(2)).execute(any(RedisScript.class), eq(key), eq("00000000000000000042"), eq("1"));
        verify(jobs).update(isNull(), any());
        verify(mapper, times(2)).selectProjectStoreIds(10L);
    }

    /** 项目版本更新后，设备只回源查询自己的门店。 */
    @Test
    @SuppressWarnings("unchecked")
    void staleProjectCacheReloadsOnlyRequestedStore() {
        HashOperations<String, Object, Object> hash = mock(HashOperations.class);
        when(redis.opsForHash()).thenReturn(hash);
        var old = new StoreAdvertisementEffectiveRespVO("1", "old.png", 0, null, 1, "41");
        var key = "{store:advertisement:10}:data:v3";
        String prior = "00000000000000000041" + JsonUtils.toJsonString(java.util.Map.of(
                "expiresAt", System.currentTimeMillis() + 60_000, "ad", old));
        when(hash.multiGet(key, List.of("all-version", "1001")))
                .thenReturn(Arrays.asList(null, prior), List.of("00000000000000000042", prior));
        when(mapper.selectVersion(10L)).thenReturn(42L);
        when(mapper.selectEffective(10L, List.of(1001L))).thenReturn(List.of(newImage()));
        when(redis.execute(any(RedisScript.class), eq(List.of(key)), eq("1001"), anyString())).thenReturn(1L);

        assertEquals("old.png", cache.getForDevice(10L, 1001L).imageUrl());
        verifyNoInteractions(mapper);
        assertEquals("new.png", cache.getForDevice(10L, 1001L).imageUrl());
        verify(mapper).selectEffective(10L, List.of(1001L));
    }

    /** 同时有多个设备缓存未命中时，各请求可以直接回源。 */
    @Test
    @SuppressWarnings("unchecked")
    void concurrentMissesCanReachTheDatabase() throws Exception {
        HashOperations<String, Object, Object> hash = mock(HashOperations.class);
        when(redis.opsForHash()).thenReturn(hash);
        var key = "{store:advertisement:10}:data:v3";
        when(hash.multiGet(key, List.of("all-version", "1001"))).thenReturn(Arrays.asList(null, null));
        when(mapper.selectVersion(10L)).thenReturn(42L);
        var enteredDatabase = new CountDownLatch(4);
        var finishQueries = new CountDownLatch(1);
        when(mapper.selectEffective(10L, List.of(1001L))).thenAnswer(call -> {
            enteredDatabase.countDown();
            assertTrue(finishQueries.await(5, TimeUnit.SECONDS));
            return List.of(newImage());
        });
        when(redis.execute(any(RedisScript.class), eq(List.of(key)), eq("1001"), anyString())).thenReturn(1L);
        var pool = Executors.newFixedThreadPool(4);
        try {
            List<Future<StoreAdvertisementEffectiveRespVO>> requests = new java.util.ArrayList<>();
            for (int i = 0; i < 4; i++) {
                requests.add(pool.submit(() -> cache.getForDevice(10L, 1001L)));
            }
            assertTrue(enteredDatabase.await(5, TimeUnit.SECONDS));
            finishQueries.countDown();
            for (var request : requests) {
                assertEquals("new.png", request.get(5, TimeUnit.SECONDS).imageUrl());
            }
        } finally {
            finishQueries.countDown();
            pool.shutdownNow();
        }
    }

    private StoreAdvertisementRefreshDO job(boolean allStores, String storeIds) {
        StoreAdvertisementRefreshDO job = new StoreAdvertisementRefreshDO();
        job.setId(42L);
        job.setBusinessId(10L);
        job.setStatus(0);
        job.setAllStores(allStores);
        job.setStoreIds(storeIds);
        return job;
    }

    private StoreAdvertisementMapper.EffectiveRow newImage() {
        var row = new StoreAdvertisementMapper.EffectiveRow();
        row.setStoreId(1001L);
        row.setAdId(2L);
        row.setImageUrl("new.png");
        row.setType(0);
        return row;
    }
}
