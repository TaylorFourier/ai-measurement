import SwiftUI

struct DemoGuideView: View {
    var body: some View {
        List {
            Section("智能图纸测量") {
                guideRow(1, "选择尺寸", "从 ISO A/B/C、JIS B、ANSI、Arch、北美和印刷尺寸中选择，也可输入自定义宽高与横竖方向。")
                guideRow(2, "扫描或导入", "使用系统文档相机自动跟踪纸边，并在保存前检查四角；已有扫描图可以直接从相册导入。")
                guideRow(3, "本地读取图元", "高清扫描页会直接用于提取直线、圆弧和多边形，并把纸面长度标在图元旁。")
                guideRow(4, "Werk24 云端精读", "配置自有代理后，可主动上传图纸，提取标称尺寸、公差、材料、孔和螺纹；本地结果仍会保留。")
                guideRow(5, "缩放与补测", "在结果图上双指缩放，放大后拖动查看；仍可点击并拖动 A/B 点进行手动补测。")
                guideRow(6, "输入比例", "自动标签显示纸面长度；手动 A/B 结果可按 1:N 换算工程距离。")
            }

            Section("LiDAR 空间测量") {
                guideRow(1, "扫描环境", "缓慢移动手机，等待跟踪稳定并识别物体表面。")
                guideRow(2, "选择 A 与 B", "依次点击两个空间位置；系统优先使用 LiDAR 深度，并显示每个点的来源。")
                guideRow(3, "检查质量", "低置信、镜面或透明表面应换角度重测；跟踪受限时不会接受新点。")
            }

            Section("本版功能") {
                Label("支持 65 种以上标准图纸规格与自定义尺寸", systemImage: "checkmark.circle")
                Label("自动矫正图纸并识别、合并和标注直线尺寸", systemImage: "checkmark.circle")
                Label("保存扫描前检查四角，进入结果后可缩放和平移查看", systemImage: "checkmark.circle")
                Label("可通过安全代理使用 Werk24 V2 提取工程图结构化数据", systemImage: "checkmark.circle")
                Label("保留手动 A/B 标点与工程比例换算", systemImage: "checkmark.circle")
                Label("用 ARKit 世界跟踪与 LiDAR 测量三维两点距离", systemImage: "checkmark.circle")
            }

            Section("重要边界") {
                Text("自动直线识别会过滤文字小笔画和极短边，但复杂彩图、曲线、虚线、遮挡、反光或模糊仍可能造成漏检和误检。关键尺寸必须复核。")
                Text("页面尺寸选择错误、打印缩放或图纸没有完整入镜，会直接造成比例错误。")
                Text("±5 mm 是待用真值测试页验证的纸面目标，不是计量认证；工程误差还会随比例放大。")
            }
        }
        .navigationTitle("使用说明")
    }

    private func guideRow(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.blue, in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }
}
