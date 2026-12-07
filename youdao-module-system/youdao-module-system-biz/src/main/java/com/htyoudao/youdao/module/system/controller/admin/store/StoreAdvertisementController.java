package com.htyoudao.youdao.module.system.controller.admin.store;

import com.htyoudao.youdao.framework.common.pojo.CommonResult;
import com.htyoudao.youdao.framework.common.pojo.PageResult;
import com.htyoudao.youdao.framework.context.BusinessContextHolder;
import com.htyoudao.youdao.module.system.controller.admin.store.vo.advertisement.StoreAdvertisementRespVO;
import com.htyoudao.youdao.module.system.controller.admin.store.vo.advertisement.StoreAdvertisementSaveReqVO;
import com.htyoudao.youdao.module.system.service.storeadvertisement.StoreAdvertisementService;
import com.htyoudao.youdao.module.system.service.storeadvertisement.StoreAdvertisementCacheService;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Positive;
import jakarta.validation.constraints.Size;
import lombok.RequiredArgsConstructor;
import org.springframework.security.access.prepost.PreAuthorize;
import org.springframework.validation.annotation.Validated;
import org.springframework.web.bind.annotation.*;
import org.springframework.web.multipart.MultipartFile;

import static com.htyoudao.youdao.framework.common.pojo.CommonResult.success;

@Tag(name = "管理后台 - 门店广告图")
@RestController
@RequestMapping("/system/store/advertisement")
@RequiredArgsConstructor
@Validated
public class StoreAdvertisementController {
    private final StoreAdvertisementService service;
    private final StoreAdvertisementCacheService cache;

    /** 分页展示门店广告图。 */
    @GetMapping("/page")
    @PreAuthorize("@ss.hasPermission('system:store:query')")
    public CommonResult<PageResult<StoreAdvertisementRespVO>> page(
            @RequestParam(defaultValue = "1") @Min(1) int pageNo,
            @RequestParam(defaultValue = "20") @Min(1) @Max(100) int pageSize) {
        return success(service.page(pageNo, pageSize));
    }

    /** 读取编辑回显信息。 */
    @GetMapping("/get")
    @PreAuthorize("@ss.hasPermission('system:store:query')")
    public CommonResult<StoreAdvertisementRespVO> get(@RequestParam @Positive long id) {
        return success(service.get(id));
    }

    /** 上传 JPG 或 PNG 广告图。 */
    @PostMapping("/upload")
    @PreAuthorize("@ss.hasPermission('system:store:add') or @ss.hasPermission('system:store:update')")
    public CommonResult<String> upload(@RequestParam("file") MultipartFile file) {
        return success(service.upload(file));
    }

    /** 创建广告草稿。 */
    @PostMapping("/create")
    @PreAuthorize("@ss.hasPermission('system:store:add')")
    public CommonResult<String> create(@Valid @RequestBody StoreAdvertisementSaveReqVO req) {
        return success(service.create(req));
    }

    /** 保存广告修改。 */
    @PutMapping("/update")
    @PreAuthorize("@ss.hasPermission('system:store:update')")
    public CommonResult<StoreAdvertisementRespVO.Change> update(@Valid @RequestBody StoreAdvertisementSaveReqVO req) {
        return afterSave(service.update(req));
    }

    /** 将草稿发布到适用门店。 */
    @PutMapping("/publish")
    @PreAuthorize("@ss.hasPermission('system:store:update')")
    public CommonResult<StoreAdvertisementRespVO.Change> publish(@Valid @RequestBody PublishReq req) {
        return afterSave(service.publish(req.id()));
    }

    /** 删除自定义广告并重新计算生效图。 */
    @DeleteMapping("/delete")
    @PreAuthorize("@ss.hasPermission('system:store:delete')")
    public CommonResult<StoreAdvertisementRespVO.Change> delete(@RequestParam @Positive long id) {
        return afterSave(service.delete(id));
    }

    /** 预览当前图片和门店点餐码的组合。 */
    @PostMapping("/preview")
    @PreAuthorize("@ss.hasPermission('system:store:query')")
    public CommonResult<StoreAdvertisementService.Preview> preview(@Valid @RequestBody PreviewReq req) {
        return success(service.preview(req.imageUrl(), req.type(), req.storeId()));
    }

    /** 查询广告缓存刷新进度。 */
    @GetMapping("/refresh-status")
    @PreAuthorize("@ss.hasPermission('system:store:query')")
    public CommonResult<Integer> refreshStatus(@RequestParam @Positive long refreshVersion) {
        return success(service.refreshStatus(refreshVersion));
    }

    /** 保存事务结束后失效缓存，再返回操作结果。 */
    private CommonResult<StoreAdvertisementRespVO.Change> afterSave(StoreAdvertisementRespVO.Change change) {
        cache.refreshNow(BusinessContextHolder.getRequiredBusinessId(), change.refreshVersion());
        return success(change);
    }

    public record PublishReq(@NotNull @Positive Long id) {}
    public record PreviewReq(@NotBlank @Size(max = 1024) String imageUrl,
                             @NotNull @Min(0) @Max(1) Integer type, @NotNull @Positive Long storeId) {}
}
