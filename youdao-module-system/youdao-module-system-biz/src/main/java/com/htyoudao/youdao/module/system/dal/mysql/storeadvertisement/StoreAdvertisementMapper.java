package com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement;

import com.htyoudao.youdao.framework.mybatis.core.mapper.BaseMapperX;
import com.htyoudao.youdao.module.system.dal.dataobject.storeadvertisement.StoreAdvertisementDO;
import lombok.Data;
import org.apache.ibatis.annotations.Mapper;
import org.apache.ibatis.annotations.Param;
import org.apache.ibatis.annotations.Select;

import java.time.LocalDateTime;
import java.util.Collection;
import java.util.List;

/** 门店广告配置及生效规则查询。 */
@Mapper
public interface StoreAdvertisementMapper extends BaseMapperX<StoreAdvertisementDO> {

    /** 读取项目内需要回填广告缓存的门店编号。 */
    @Select("SELECT store_id FROM system_store_info WHERE business_id = #{businessId} AND deleted = 0 ORDER BY store_id")
    List<Long> selectProjectStoreIds(@Param("businessId") long businessId);

    /** 每家门店选最新一条已发布广告，缺少点餐码时回退默认图。 */
    @Select("""
            <script>
            SELECT s.store_id AS storeId, COALESCE(a.id, d.id) AS adId,
                   COALESCE(a.image_url, d.image_url) AS imageUrl, COALESCE(a.type, d.type) AS type,
                   COALESCE(a.last_published_at, d.last_published_at) AS lastPublishedAt,
                   (a.id IS NULL) AS defaultFlag
            FROM system_store_info s
            JOIN system_store_advertisement d ON d.business_id = s.business_id AND d.default_flag = 1 AND d.deleted = 0
            LEFT JOIN system_store_advertisement a ON a.id = (
                SELECT c.id FROM system_store_advertisement c
                WHERE c.business_id = s.business_id AND c.deleted = 0 AND c.default_flag = 0
                  AND c.publish_status = 1
                  AND (c.scope = 0 OR EXISTS (
                      SELECT 1 FROM system_store_advertisement_store r
                      WHERE r.business_id = c.business_id AND r.ad_id = c.id
                        AND r.store_id = s.store_id AND r.deleted = 0
                  ))
                ORDER BY c.last_published_at DESC, c.id DESC LIMIT 1
            ) AND (a.type = 0 OR NULLIF(TRIM(s.store_qrcode_image), '') IS NOT NULL)
            WHERE s.business_id = #{businessId} AND s.deleted = 0 AND s.store_id IN
            <foreach collection="storeIds" item="storeId" open="(" separator="," close=")">#{storeId}</foreach>
            </script>
            """)
    List<EffectiveRow> selectEffective(@Param("businessId") long businessId,
                                      @Param("storeIds") Collection<Long> storeIds);

    /** 锁住项目默认行，保证刷新版本按提交顺序产生。 */
    @Select("SELECT id FROM system_store_advertisement WHERE business_id = #{businessId} AND default_flag = 1 AND deleted = 0 FOR UPDATE")
    Long lockDefaultId(@Param("businessId") long businessId);

    /** 查询单个项目当前配置版本。 */
    @Select("SELECT COALESCE(MAX(id), 0) FROM system_store_advertisement_refresh WHERE business_id = #{businessId}")
    long selectVersion(@Param("businessId") long businessId);

    @Data
    class EffectiveRow {
        private Long storeId;
        private Long adId;
        private String imageUrl;
        private Integer type;
        private LocalDateTime lastPublishedAt;
        private Boolean defaultFlag;
    }
}
