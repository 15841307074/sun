package com.htyoudao.youdao.module.member.service.pointsLog.archive;

import java.time.LocalDate;
import java.time.LocalDateTime;

final class PointsArchiveCutoff {

    private static final int SETTLEMENT_DAY = 28;

    private PointsArchiveCutoff() {
    }

    /** 取上海时间最近已到的 28 日零点再往前一年，避免补跑提前扣分。 */
    static LocalDateTime forShanghaiTime(LocalDateTime now) {
        LocalDate settlement = now.toLocalDate().withDayOfMonth(SETTLEMENT_DAY);
        if (now.toLocalDate().isBefore(settlement)) {
            settlement = settlement.minusMonths(1);
        }
        return settlement.minusYears(1).atStartOfDay();
    }
}
