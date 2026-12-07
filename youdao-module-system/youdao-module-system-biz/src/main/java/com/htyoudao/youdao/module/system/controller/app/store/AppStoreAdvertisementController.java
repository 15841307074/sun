package com.htyoudao.youdao.module.system.controller.app.store;

import com.htyoudao.youdao.framework.common.exception.ServiceException;
import com.htyoudao.youdao.framework.common.pojo.CommonResult;
import com.htyoudao.youdao.framework.context.BusinessContextHolder;
import com.htyoudao.youdao.framework.security.core.util.SecurityFrameworkUtils;
import com.htyoudao.youdao.module.system.controller.app.store.vo.StoreAdvertisementEffectiveRespVO;
import com.htyoudao.youdao.module.system.controller.admin.orgstore.vo.OrgStoreSelectReqVO;
import com.htyoudao.youdao.module.system.service.org.OrgStoreSelectService;
import com.htyoudao.youdao.module.system.service.storeadvertisement.StoreAdvertisementCacheService;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.constraints.Positive;
import lombok.RequiredArgsConstructor;
import org.springframework.validation.annotation.Validated;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import java.util.Set;

import static com.htyoudao.youdao.framework.common.pojo.CommonResult.success;

@Tag(name = "门店设备 - 广告图")
@RestController
@RequestMapping("/system/store/advertisement")
@RequiredArgsConstructor
@Validated
public class AppStoreAdvertisementController {
    private final OrgStoreSelectService stores;
    private final StoreAdvertisementCacheService advertisements;

    /** 按现有门店账号权限返回广告机的生效广告。 */
    @GetMapping("/effective")
    public CommonResult<StoreAdvertisementEffectiveRespVO> effective(@RequestParam @Positive Long storeId) {
        Long businessId = BusinessContextHolder.getRequiredBusinessId();
        OrgStoreSelectReqVO scope = new OrgStoreSelectReqVO();
        scope.setIncludeStoreIds(Set.of(storeId));
        if (SecurityFrameworkUtils.getLoginUserId() == null || !stores.storeIds(scope).contains(storeId)) {
            throw new ServiceException(403, "没有该门店的广告图访问权限");
        }
        return success(advertisements.getForDevice(businessId, storeId));
    }
}
