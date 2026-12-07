package com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement;

import com.htyoudao.youdao.framework.mybatis.core.mapper.BaseMapperX;
import com.htyoudao.youdao.module.system.dal.dataobject.storeadvertisement.StoreAdvertisementStoreDO;
import org.apache.ibatis.annotations.Delete;
import org.apache.ibatis.annotations.Insert;
import org.apache.ibatis.annotations.Mapper;
import org.apache.ibatis.annotations.Param;

import java.util.List;

/** 门店广告图数据访问。 */
@Mapper
public interface StoreAdvertisementStoreMapper extends BaseMapperX<StoreAdvertisementStoreDO> {
    /** 删除广告旧范围关系。 */
    @Delete("DELETE FROM system_store_advertisement_store WHERE business_id = #{businessId} AND ad_id = #{adId}")
    void deleteForAd(@Param("businessId") long businessId, @Param("adId") long adId);

    /** 分批写入广告指定门店。 */
    @Insert("""
            <script>
            INSERT INTO system_store_advertisement_store (business_id, ad_id, store_id) VALUES
            <foreach collection="ids" item="id" separator=",">(#{businessId}, #{adId}, #{id})</foreach>
            </script>
            """)
    void insertStores(@Param("businessId") long businessId, @Param("adId") long adId, @Param("ids") List<Long> ids);
}
