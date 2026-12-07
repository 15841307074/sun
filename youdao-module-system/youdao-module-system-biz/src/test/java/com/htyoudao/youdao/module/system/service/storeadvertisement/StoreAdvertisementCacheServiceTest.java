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
import org.springframework.scheduling.concurrent.ThreadPoolTaskExecutor;
import org.springframework.test.util.ReflectionTestUtils;
import org.springframework.transaction.PlatformTransactionManager;

import java.util.Arrays;
import java.util.List;
import java.util.concurrent.Callable;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.Future;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.mockito.Mockito.*;

class StoreAdvertisementCacheServiceTest {
    private final ThreadPoolTaskExecutor executor = mock(ThreadPoolTaskExecutor.class);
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

    /** 缺少项目时不提交广告查询。 */
    @Test
    void missingBusinessSkipsExecutor() {
        assertNull(cache.getForDevice(null, 1L));
        verifyNoInteractions(executor);
    }

    /** 广告线程池忙时返回空广告，广告机可以继续展示上次结果。 */
    @Test
    void saturatedExecutorDoesNotWaitForAdvertisement() {
        setReadExecutor();
        when(executor.submit(org.mockito.ArgumentMatchers.<Callable<StoreAdvertisementEffectiveRespVO>>any()))
                .thenThrow(new RejectedExecutionException());

        assertNull(cache.getForDevice(10L, 1L));
    }

    /** 超时后取消广告查询并结束本次取图。 */
    @Test
    @SuppressWarnings("unchecked")
    void slowLookupIsCancelledAfterBudget() throws Exception {
        setReadExecutor();
        Future<StoreAdvertisementEffectiveRespVO> task = mock(Future.class);
        when(executor.submit(org.mockito.ArgumentMatchers.<Callable<StoreAdvertisementEffectiveRespVO>>any()))
                .thenReturn(task);
        when(task.get(150, TimeUnit.MILLISECONDS)).thenThrow(new TimeoutException());

        assertNull(cache.getForDevice(10L, 1L));
        verify(task).cancel(true);
    }

    /** 单门店保存只失效指定店的缓存。 */
    @Test
    @SuppressWarnings("unchecked")
    void singleStoreInvalidatesOnlyItsCache() {
        when(jobs.selectById(42L)).thenReturn(job(false, "[1001]"));
        var key = List.of("{store:advertisement:10}:data:v3");
        when(redis.execute(any(RedisScript.class), eq(key), eq("00000000000000000042"), eq("0"), eq("1001")))
                .thenReturn(1L);

        cache.refreshNow(10L, "42");

        verify(redis).execute(any(RedisScript.class), eq(key), eq("00000000000000000042"), eq("0"), eq("1001"));
        verify(jobs).update(isNull(), any());
        verifyNoInteractions(mapper, executor);
    }

    /** 全项目更新只修改版本，缓存失败则保留任务等待重试。 */
    @Test
    @SuppressWarnings("unchecked")
    void allStoresBumpOneVersionAndKeepTaskOnRedisFailure() {
        when(jobs.selectById(42L)).thenReturn(job(true, null));
        var key = List.of("{store:advertisement:10}:data:v3");
        when(redis.execute(any(RedisScript.class), eq(key), eq("00000000000000000042"), eq("1")))
                .thenReturn(null, 1L);

        cache.refreshNow(10L, "42");
        verify(jobs, never()).update(isNull(), any());
        cache.refreshNow(10L, "42");

        verify(redis, times(2)).execute(any(RedisScript.class), eq(key), eq("00000000000000000042"), eq("1"));
        verify(jobs).update(isNull(), any());
        verifyNoInteractions(mapper, executor);
    }

    /** 项目版本更新后，设备只回源查询自己的门店。 */
    @Test
    @SuppressWarnings("unchecked")
    void staleProjectCacheReloadsOnlyRequestedStore() throws Exception {
        setReadExecutor();
        when(executor.submit(org.mockito.ArgumentMatchers.<Callable<StoreAdvertisementEffectiveRespVO>>any()))
                .thenAnswer(call -> CompletableFuture.completedFuture(
                        call.<Callable<StoreAdvertisementEffectiveRespVO>>getArgument(0).call()));
        HashOperations<String, Object, Object> hash = mock(HashOperations.class);
        when(redis.opsForHash()).thenReturn(hash);
        var old = new StoreAdvertisementEffectiveRespVO("1", "old.png", 0, null, 1, "41");
        var key = "{store:advertisement:10}:data:v3";
        String prior = "00000000000000000041" + JsonUtils.toJsonString(java.util.Map.of(
                "expiresAt", System.currentTimeMillis() + 60_000, "ad", old));
        when(hash.multiGet(key, List.of("all-version", "1001")))
                .thenReturn(Arrays.asList(null, prior), List.of("00000000000000000042", prior));
        var latest = new StoreAdvertisementMapper.EffectiveRow();
        latest.setAdId(2L);
        latest.setImageUrl("new.png");
        latest.setType(0);
        when(mapper.selectVersion(10L)).thenReturn(42L);
        when(mapper.selectEffective(10L, List.of(1001L))).thenReturn(List.of(latest));
        when(redis.execute(any(RedisScript.class), eq(List.of(key)), eq("1001"), anyString())).thenReturn(1L);

        assertEquals("old.png", cache.getForDevice(10L, 1001L).imageUrl());
        verifyNoInteractions(mapper);
        assertEquals("new.png", cache.getForDevice(10L, 1001L).imageUrl());
        verify(mapper).selectEffective(10L, List.of(1001L));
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

    /** 注入测试线程池。 */
    private void setReadExecutor() {
        ReflectionTestUtils.setField(cache, "readExecutor", executor);
    }
}
