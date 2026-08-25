# AI 智能量尺 iOS Demo

这是一个在 iPhone 真机上运行的图纸与空间测量原型。当前主流程面向包装展开图、工程图和其他具有清晰直线结构的纸面图纸。

## 当前功能

- **智能图纸**：选择实际纸张尺寸与方向，拍摄后先在本机完成文档扫描（纸面分割、弯曲校正、透视裁切、去阴影与外观恢复），再合并断开的共线直线，并单独识别圆形的直径和圆周长。
- **手动补测**：自动结果之外仍可选择、拖动 A/B 两点，并按 `1:N` 比例换算工程距离。
- **相机交互**：拍摄时可点击屏幕对焦、双指缩放；拍摄后可最高 8 倍缩放并拖动结果图。
- **空间测量**：使用 ARKit 世界跟踪，优先以 LiDAR 场景深度确定 A/B 三维坐标。
- **传统扫描对照**：独立“扫描”入口使用 Apple Vision 检测纸张、Core Image 透视校正，再由 OpenCV 输出彩色、灰度或黑白扫描图，便于与 DocRes 直接比较。

双摄实验入口已按当前产品要求暂时移除。

## 图纸尺寸

尺寸选择覆盖 ISO A0-A10、B0-B10、C0-C10、日本 JIS B0-B10、ANSI A-E、Arch A-E/E1、Letter、Legal、Tabloid、Executive、RA/SRA 等常用印刷尺寸，并支持自定义毫米宽高与横竖方向。

所有尺寸均使用图纸边界自动检测与透视矫正。

## 本地文档扫描（DocRes）

相机先启用系统标定的几何镜头畸变校正；拍照后的默认处理顺序是：规范照片方向 → MBD 纸面掩膜 → DocRes 位移场 `dewarping` → 按所选纸张尺寸检测、裁切与透视校正 → `deshadowing` → `appearance` → 直线、圆与文字等图元识别。照片和模型输入都只在设备本地处理，不上传服务器。

移植覆盖官方推理入口的 `dewarping`、`deshadowing`、`appearance`、`deblurring`、`binarization` 与 `end2end` 六种任务。量尺拍照流程采用 `end2end` 中适合工程图的几何校正、去阴影和外观恢复部分。为保留细线并控制 iPhone 内存峰值，移动端会在 256 px 预测低频画面校正量，再把校正量应用回最长边 1600 px 的纸面图，而不是把 256 px 网络输出直接放大。

Core ML 包来自 [DocRes 官方仓库](https://github.com/ZZZHANG-jx/DocRes)的 MIT 许可代码与官方权重：

- `DocRes.mlpackage`：提示驱动 Restormer，FP16 约 30 MB，输入 256×256。
- `DocResMBD.mlpackage`：纸张前景分割 DeepLab，FP16 约 113 MB，输入 448×448。
- 原项目许可保留在 `AIMeasureDemo/Models/DocRes-LICENSE.txt`。

模型转换可复现：`tools/convert_docres_coreml.py` 会在读取 checkpoint 前校验固定 SHA-256，并以 `weights_only=True` 加载；`tools/validate_docres_coreml.py` 用同一随机输入对比官方 PyTorch 与 Core ML 的数值输出。模型或某一步推理失败时，主流程会回退到原有的系统页面检测和透视校正，不阻断测量。

## 传统文档扫描（Vision + Core Image + OpenCV）

底部“扫描”标签页提供完全本地、无需神经网络模型的对照流程：Vision 从照片候选矩形中优先选择面积更大的完整纸张，Core Image 将其纠正为精确 A4 比例，OpenCV 再执行宽尺度光照均衡和保守降噪。彩色模式保留图纸颜色；灰度模式用于黑色工程图；黑白模式采用全局 Otsu 阈值，避免把拍摄显示器时的摩尔纹误认为文档线条。

OpenCV 固定为 `4.10.0`，通过 [opencv-spm](https://github.com/yeatse/opencv-spm) 的 XCFramework 接入并由 `Package.resolved` 锁定提交。二进制由 Xcode 首次构建时自动下载，不存入本仓库。Objective-C++ 桥接位于 `AIMeasureDemo/OpenCV`，扫描编排位于 `VisionOpenCVScanProcessor.swift`。OpenCV 采用 Apache License 2.0，许可副本保留在 `AIMeasureDemo/OpenCV/OpenCV-LICENSE.txt`。

## 自动图元识别

页面矫正后，应用使用系统视觉框架提取轮廓，再按实际纸张宽高换算毫米长度。短碎片会先保留，随后依据方向、横向偏移和断口宽度进行多轮共线合并，因此被尺寸文字、箭头或轻微噪点打断的直线仍可恢复为整体。页面外框、重复墨线双边和文字小笔画会被过滤。圆形使用带角度覆盖验证的鲁棒拟合，即使被直径线或斜线穿过，也只输出一个直径/圆周结果。复杂图纸最多保留 120 条结构直线，并使用单层异步画布统一绘制。

自动识别并不等同于解析原始 CAD/PDF 矢量坐标。当前可稳定处理直线和圆；任意样条曲线、虚线、复杂彩图、严重遮挡和极端反光仍可能造成漏检或误检。DocRes 可改善阴影、曝光和常见纸张卷曲，但不能从完全丢失的像素中恢复真实几何，关键尺寸应使用手动 A/B 或物理量具复核。

## 性能处理

相机照片在压缩数据解码阶段将长边限制到 `2048 px`，避免完整解码 12/24/48 MP 照片。DocRes 几何工作图和页面矫正结果的长边限制为 `1600 px`；MBD 使用 448 px 输入，位移场和画面恢复使用 256 px 输入。模型推理、页面检测、透视矫正和直线识别均在后台任务中完成。自动标注由一个异步画布集中渲染，避免为每个尺寸创建独立界面控件导致滚动和缩放卡顿。

## 运行

1. 用 Xcode 打开 `AIMeasureDemo.xcodeproj`。
2. 在 `AIMeasureDemo` target 的 Signing & Capabilities 中选择开发团队。
3. 选择已开启开发者模式的 iPhone 并运行。
4. 首次构建时等待 Xcode 自动下载锁定版本的 OpenCV XCFramework。
5. 首次进入相关模式时允许相机和空间感知权限。

最低系统版本为 iOS 17。OpenCV 静态链接进 App，运行时不需要服务器或额外安装。

## 测量边界

纸面 `±5 mm` 是待用真值图纸验证的工程目标，不是计量认证。选择错误的纸张尺寸、打印缩放、页面边界误检或图纸没有完整入镜都会引入系统性比例错误。工程距离误差会随 `1:N` 比例同步放大。
