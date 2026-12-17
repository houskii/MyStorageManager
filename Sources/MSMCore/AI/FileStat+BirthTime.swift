import Foundation

extension FileStat {
    /// 路径本身的创建时间（st_birthtimespec），不是子树最新修改时间。
    public static func birthTime(_ path: String) -> Int64? {
        var info = stat()
        guard Darwin.lstat(path, &info) == 0 else { return nil }
        let seconds = Int64(info.st_birthtimespec.tv_sec)
        return seconds > 0 ? seconds : nil
    }
}
