package com.htyoudao.youdao.module.system.dal.dataobject.storeadvertisement;

import com.baomidou.mybatisplus.annotation.IdType;
import com.baomidou.mybatisplus.annotation.TableId;
import com.baomidou.mybatisplus.annotation.TableName;
import com.htyoudao.youdao.framework.mybatis.core.dataobject.BusinessBaseDO;
import lombok.Data;
import lombok.EqualsAndHashCode;
import java.time.LocalDateTime;

/** 门店广告图缓存刷新任务。 */
@Data
@EqualsAndHashCode(callSuper = true)
@TableName("system_store_advertisement_refresh")
public class StoreAdvertisementRefreshDO extends BusinessBaseDO {
    @TableId(type = IdType.AUTO)
    private Long id;
    private Boolean allStores;
    private String storeIds;
    private Long cursorStoreId;
    private Integer status;
    private Integer attempts;
    private LocalDateTime nextAt;
}
