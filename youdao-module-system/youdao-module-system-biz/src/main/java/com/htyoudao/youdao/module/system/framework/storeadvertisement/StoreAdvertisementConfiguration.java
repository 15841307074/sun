package com.htyoudao.youdao.module.system.framework.storeadvertisement;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.scheduling.concurrent.ThreadPoolTaskExecutor;

@Configuration
public class StoreAdvertisementConfiguration {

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
