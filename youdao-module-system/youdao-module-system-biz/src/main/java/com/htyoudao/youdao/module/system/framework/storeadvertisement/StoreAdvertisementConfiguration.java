package com.htyoudao.youdao.module.system.framework.storeadvertisement;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.scheduling.concurrent.ThreadPoolTaskExecutor;

@Configuration
public class StoreAdvertisementConfiguration {

    /** 广告机查询单独限并发，繁忙时可继续使用上次成功结果。 */
    @Bean
    public ThreadPoolTaskExecutor storeAdvertisementReadExecutor() {
        ThreadPoolTaskExecutor executor = new ThreadPoolTaskExecutor();
        executor.setCorePoolSize(2);
        executor.setMaxPoolSize(2);
        executor.setQueueCapacity(0);
        executor.setThreadNamePrefix("store-advertisement-read-");
        return executor;
    }

    /** 为广告刷新分配单独的有界线程池。 */
    @Bean
    public ThreadPoolTaskExecutor storeAdvertisementExecutor() {
        ThreadPoolTaskExecutor executor = new ThreadPoolTaskExecutor();
        executor.setCorePoolSize(1);
        executor.setMaxPoolSize(1);
        executor.setQueueCapacity(32);
        executor.setThreadNamePrefix("store-advertisement-");
        return executor;
    }
}
