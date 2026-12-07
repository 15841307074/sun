package com.htyoudao.youdao.module.system.dal.dataobject.storeadvertisement;

import com.baomidou.mybatisplus.annotation.IdType;
import com.baomidou.mybatisplus.annotation.TableId;
import com.baomidou.mybatisplus.annotation.TableName;
import com.htyoudao.youdao.framework.mybatis.core.dataobject.BusinessBaseDO;
import lombok.Data;
import lombok.EqualsAndHashCode;
import java.time.LocalDateTime;

/** 门店广告图持久化记录。 */
@Data
@EqualsAndHashCode(callSuper = true)
@TableName("system_store_advertisement")
public class StoreAdvertisementDO extends BusinessBaseDO {
    @TableId(type = IdType.AUTO)
    private Long id;
    private String name;
    private String imageUrl;
    private String type;
    private String scope;
    private Boolean defaultFlag;
    private String publishStatus;
    private LocalDateTime lastPublishedAt;
}
