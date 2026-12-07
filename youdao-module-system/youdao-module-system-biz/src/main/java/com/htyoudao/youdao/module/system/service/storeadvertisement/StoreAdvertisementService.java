package com.htyoudao.youdao.module.system.service.storeadvertisement;

import com.htyoudao.youdao.framework.common.pojo.PageResult;
import com.htyoudao.youdao.module.system.controller.admin.store.vo.advertisement.StoreAdvertisementRespVO;
import com.htyoudao.youdao.module.system.controller.admin.store.vo.advertisement.StoreAdvertisementSaveReqVO;
import org.springframework.web.multipart.MultipartFile;

public interface StoreAdvertisementService {
    /** 分页查询当前项目的广告图。 */
    PageResult<StoreAdvertisementRespVO> page(int pageNo, int pageSize);
    /** 查询可访问的广告图详情。 */
    StoreAdvertisementRespVO get(long id);
    /** 上传并校验广告图片。 */
    String upload(MultipartFile file);
    /** 创建待发布广告。 */
    String create(StoreAdvertisementSaveReqVO req);
    /** 更新草稿或发布中的广告。 */
    StoreAdvertisementRespVO.Change update(StoreAdvertisementSaveReqVO req);
    /** 发布广告图。 */
    StoreAdvertisementRespVO.Change publish(long id);
    /** 删除自定义广告。 */
    StoreAdvertisementRespVO.Change delete(long id);
    /** 查询缓存任务状态。 */
    String refreshStatus(long version);
    /** 取得指定门店的预览参数。 */
    Preview preview(String imageUrl, StoreAdvertisementSaveReqVO.Type type, long storeId);

    /** 图片与扫码叠加参数。 */
    record Preview(String imageUrl, String qrCodeUrl, String renderMode, boolean missingQrCode) {}
}
