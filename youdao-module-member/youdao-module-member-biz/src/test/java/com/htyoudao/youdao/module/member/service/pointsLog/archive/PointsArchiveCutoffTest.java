package com.htyoudao.youdao.module.member.service.pointsLog.archive;

import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.CsvSource;

import java.time.LocalDateTime;

import static org.junit.jupiter.api.Assertions.assertEquals;

class PointsArchiveCutoffTest {

    /** 验证 28 日切换周期，跨月补跑、跨年及闰日均沿用正确的截止时间。 */
    @ParameterizedTest
    @CsvSource({
            "2026-12-27T23:59:59, 2025-11-28T00:00",
            "2026-12-28T00:00:00, 2025-12-28T00:00",
            "2026-12-28T02:00:00, 2025-12-28T00:00",
            "2026-12-31T23:59:59, 2025-12-28T00:00",
            "2027-01-01T00:00:00, 2025-12-28T00:00",
            "2027-01-28T00:00:00, 2026-01-28T00:00",
            "2024-02-29T06:00:00, 2023-02-28T00:00",
            "2025-02-28T00:00:00, 2024-02-28T00:00",
            "2025-03-27T23:59:59, 2024-02-28T00:00"
    })
    void usesLatestSettlementDay(LocalDateTime now, LocalDateTime expected) {
        assertEquals(expected, PointsArchiveCutoff.forShanghaiTime(now));
    }
}
