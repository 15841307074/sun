package com.htyoudao.youdao.module.promotion.service.lottery.v2;

import com.htyoudao.youdao.framework.context.BusinessContextHolder;
import com.htyoudao.youdao.module.promotion.dal.dataobject.activity.ActivityDO;
import com.htyoudao.youdao.module.promotion.dal.dataobject.lottery.LotterySettingsDO;
import com.htyoudao.youdao.module.promotion.dal.mysql.activity.ActivityMapper;
import com.htyoudao.youdao.module.promotion.dal.mysql.lottery.LotterySettingsMapper;
import com.htyoudao.youdao.module.promotion.service.activityStrore.ActivityStoreService;
import com.htyoudao.youdao.module.promotion.service.lottery.impl.LotterySettingServiceImpl;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.test.util.ReflectionTestUtils;

import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.List;

import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.Mockito.*;

class LotteryPoolResetContextTest {
    private final LotteryRuntimeLifecycle runtime = mock(LotteryRuntimeLifecycle.class);
    private final LotterySettingServiceImpl service = new LotterySettingServiceImpl();

    LotteryPoolResetContextTest() {
        LotterySettingsMapper settings = mock(LotterySettingsMapper.class);
        ActivityMapper activities = mock(ActivityMapper.class);
        when(settings.selectList(any())).thenReturn(List.of(setting(101, 10), setting(202, 20)));
        when(activities.selectList(any())).thenReturn(List.of(activity(101), activity(202)));
        ReflectionTestUtils.setField(service, "lotterySettingsMapper", settings);
        ReflectionTestUtils.setField(service, "activityMapper", activities);
        ReflectionTestUtils.setField(service, "activityStoreService", mock(ActivityStoreService.class));
        ReflectionTestUtils.setField(service, "lotteryRuntime", runtime);
    }

    @AfterEach
    void clearContext() {
        BusinessContextHolder.clear();
    }

    @Test
    void eachActivityUsesItsOwnProjectOnAnEmptyJobThread() {
        BusinessContextHolder.clear();
        List<Long> projects = new ArrayList<>();
        doAnswer(call -> projects.add(BusinessContextHolder.getRequiredBusinessId()))
                .when(runtime).reset(anyLong(), anyString());
        runBeforeSession();
        assertEquals(List.of(10L, 20L), projects);
        assertNull(BusinessContextHolder.getBusinessId());
    }

    @Test
    void failureRestoresTheOriginalProjectAndReachesTheScheduler() {
        BusinessContextHolder.setBusinessId(99L);
        doAnswer(call -> {
            assertEquals(10L, BusinessContextHolder.getRequiredBusinessId());
            throw new IllegalStateException("reset failed");
        }).when(runtime).reset(eq(101L), anyString());
        assertEquals("reset failed", assertThrows(IllegalStateException.class, this::runBeforeSession).getMessage());
        assertEquals(99L, BusinessContextHolder.getBusinessId());
    }

    private void runBeforeSession() {
        LocalDateTime now = LocalDateTime.of(2026, 11, 30, 10, 45);
        try (var clock = mockStatic(LocalDateTime.class, CALLS_REAL_METHODS)) {
            clock.when(LocalDateTime::now).thenReturn(now);
            service.lotteryPoolReset();
        }
    }

    private static LotterySettingsDO setting(long id, long project) {
        LotterySettingsDO row = new LotterySettingsDO();
        row.setActivityId(id);
        row.setBusinessId(project);
        row.setRuntimeVersion(2);
        return row;
    }

    private static ActivityDO activity(long id) {
        ActivityDO row = new ActivityDO();
        row.setId(id);
        row.setTimeRange("11:00-11:30");
        return row;
    }
}
