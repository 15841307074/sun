package com.htyoudao.youdao.module.system.service.storeadvertisement;

import com.htyoudao.youdao.module.system.controller.app.store.vo.StoreAdvertisementEffectiveRespVO;
import com.htyoudao.youdao.module.system.dal.mysql.store.SystemStoreInfoMapper;
import com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement.StoreAdvertisementMapper;
import com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement.StoreAdvertisementRefreshMapper;
import org.junit.jupiter.api.Test;
import org.redisson.api.RedissonClient;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.scheduling.concurrent.ThreadPoolTaskExecutor;
import org.springframework.test.util.ReflectionTestUtils;
import org.springframework.transaction.PlatformTransactionManager;

import java.util.concurrent.Callable;
import java.util.concurrent.Future;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

import static org.junit.jupiter.api.Assertions.assertNull;
import static org.mockito.Mockito.*;

class StoreAdvertisementCacheServiceTest {
    private final ThreadPoolTaskExecutor executor = mock(ThreadPoolTaskExecutor.class);
    private final StoreAdvertisementCacheService cache = new StoreAdvertisementCacheService(
            mock(StoreAdvertisementMapper.class), mock(StoreAdvertisementRefreshMapper.class),
            mock(SystemStoreInfoMapper.class), mock(RedissonClient.class), mock(StringRedisTemplate.class),
            mock(PlatformTransactionManager.class));

    /** 功能关闭期间不提交广告查询。 */
    @Test
    void disabledFeatureSkipsExecutor() {
        ReflectionTestUtils.setField(cache, "readExecutor", executor);

        assertNull(cache.getForDevice(10L, 1L));
        verifyNoInteractions(executor);
    }

    /** 广告线程池忙时返回空广告，广告机可以继续展示上次结果。 */
    @Test
    void saturatedExecutorDoesNotWaitForAdvertisement() {
        enableLookup();
        when(executor.submit(org.mockito.ArgumentMatchers.<Callable<StoreAdvertisementEffectiveRespVO>>any()))
                .thenThrow(new RejectedExecutionException());

        assertNull(cache.getForDevice(10L, 1L));
    }

    /** 超时后取消广告查询并结束本次取图。 */
    @Test
    @SuppressWarnings("unchecked")
    void slowLookupIsCancelledAfterBudget() throws Exception {
        enableLookup();
        Future<StoreAdvertisementEffectiveRespVO> task = mock(Future.class);
        when(executor.submit(org.mockito.ArgumentMatchers.<Callable<StoreAdvertisementEffectiveRespVO>>any()))
                .thenReturn(task);
        when(task.get(50, TimeUnit.MILLISECONDS)).thenThrow(new TimeoutException());

        assertNull(cache.getForDevice(10L, 1L));
        verify(task).cancel(true);
    }

    /** 启用列表广告读取并注入测试线程池。 */
    private void enableLookup() {
        ReflectionTestUtils.setField(cache, "enabled", true);
        ReflectionTestUtils.setField(cache, "readExecutor", executor);
    }
}
