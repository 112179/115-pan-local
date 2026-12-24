import Foundation

/// 容器运行环境检测（Gnoix / LiveContainer）。
///
/// 客态 App 在容器里启动时会经过宿主 dyld / `dlopen` 介入，文件访问、动态库加载和
/// 定时器唤醒的成本都比原生安装高；这里用容器注入的环境变量做保守判断，只用来
/// 调整轮询频率、日志/诊断频率等运行时参数，**不影响任何业务流程或界面功能**。
enum RuntimeEnvironment {
    /// 容器注入的环境变量键（来自 Gnoix / LiveContainer 宿主）。
    private static let keys = [
        "GNOIX_CURRENT_GUEST_APP_PATH",
        "GNOIX_REAL_DOCUMENTS",
        "LC_HOME_PATH",
        "LC_GLOBAL_TWEAKS_FOLDER",
        "LCTweakFolder",
    ]

    static let isContainer: Bool = {
        let env = ProcessInfo.processInfo.environment
        return keys.contains { env[$0] != nil }
    }()
}
