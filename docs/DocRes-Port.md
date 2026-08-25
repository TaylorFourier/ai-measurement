# DocRes iOS 移植记录

## 上游与许可

- 上游：<https://github.com/ZZZHANG-jx/DocRes>
- 固定源码提交：`d3e3a18c7c7ad10e4615ca2eb6a10f83128d8560`
- 许可：MIT，Copyright (c) 2024 Jiaxin Zhang
- App 内许可副本：`AIMeasureDemo/Models/DocRes-LICENSE.txt`

## 权重来源与完整性

官方 README 指向 OneDrive；转换时使用内容相同的 Hugging Face 镜像，并在反序列化前校验 SHA-256：

| 网络 | 下载地址 | SHA-256 |
|---|---|---|
| DocRes | <https://huggingface.co/DaVinciCode/doctra-docres-main/resolve/main/docres.pkl?download=true> | `1d6a89d754fe1e58ffd1865eab0ef3f03344798d39197b2d9a77ce4fbc8c02fd` |
| MBD | <https://huggingface.co/DaVinciCode/doctra-docres-mbd/resolve/main/mbd.pkl?download=true> | `7c2dc15a6b0e613adf7c3a794891f44caef544b92c5898ac610ae689e9cd9085` |

Checkpoint 使用 PyTorch `weights_only=True` 加载。App 不包含原始 pickle 或 optimizer state，只包含 FP16 Core ML 权重。

## Core ML 接口

| 模型 | 输入 | 输出 | 用途 |
|---|---|---|---|
| `DocRes` | `[1,6,256,256]` Float32 | `[1,3,256,256]` Float32 | 位移场与五种提示恢复任务 |
| `DocResMBD` | `[1,3,448,448]` Float32 RGB | `[1,1,448,448]` Float32 | 纸面概率掩膜 |

DocRes 六个输入通道保持官方 OpenCV 顺序：B、G、R 图像通道，随后是三个任务提示通道。`dewarping` 提示为归一化 X 坐标、Y 坐标、纸面掩膜。输出前两个通道与基础坐标相加，执行 15 次 3×3 replicate box blur，最后以双线性采样映射原工作图。

## App 流程

1. AVCaptureDevice 几何镜头畸变校正。
2. 规范 UIImage 方向，长边限制到 1600 px。
3. MBD 448 px 分割，3 次膨胀和 3 次腐蚀，阈值 100/255。
4. DocRes 256 px 位移场弯曲校正。
5. Vision 页面边界检测、透视裁切，并严格应用用户所选纸张宽高比。
6. DocRes `deshadowing`、`appearance`。
7. 将低频画面校正映射回 1600 px 页面，保留工程细线。
8. 对扫描结果执行 M-LSD、轮廓、OCR 与圆拟合。

任何 DocRes 阶段失败都会保留原有页面检测/透视校正作为回退路径，并在界面状态卡中说明。

## 验证结果

在官方 `input/for_dewarping.png` 上对比 PyTorch 与 Core ML：

- DocRes 256：平均绝对误差 `0.0011333`，最大绝对误差 `0.0102077`。
- MBD 448：平均绝对误差 `0.0005972`。
- MBD 按 100/255 二值化后：像素一致率 `99.9796%`，IoU `99.9661%`。

转换：`tools/convert_docres_coreml.py`。数值复核：`tools/validate_docres_coreml.py`。
