// 无 App host 的数据库回归：用生产迁移构造 v28 合成库，再关闭连接并从磁盘升级。
import Foundation
import GRDB

@main
enum GRDBMigrationSmoke {
    /// 既验证 v29 保留下来的用户行，也验证提交、失败回滚和观察到的值。
    static func main() async throws {
        let path = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("fixture.sqlite").path
        var migrator = DatabaseMigrator()
        DatabaseMigrations.registerAll(into: &migrator)
        let seed = "INSERT INTO tags (id,name,created_at,updated_at) VALUES ('r01','fixture','2026','2026')"
        do {
            let old = try DatabaseQueue(path: path)
            try migrator.migrate(old, upTo: "v28-release-1.9.7")
            try await old.write { try $0.execute(sql: seed) }
            try old.close()
        }
        let pool = try DatabasePool(path: path)
        try migrator.migrate(pool)
        let migrated = try await pool.read { try $0.tableExists("gist_documents") }
        precondition(migrated)
        let observation = ValueObservation.tracking { try String.fetchOne($0, sql: "SELECT name FROM tags WHERE id = 'r01'") }
        var values = observation.values(in: pool).makeAsyncIterator()
        let initial = try await values.next()
        precondition(initial == "fixture")
        do {
            try await pool.write { db in
                try db.execute(sql: "UPDATE tags SET name = 'partial' WHERE id = 'r01'")
                try db.execute(sql: seed) // 重复主键：整笔事务应被回滚。
            }
            fatalError("expected primary key constraint")
        } catch let error as DatabaseError { precondition(error.resultCode == .SQLITE_CONSTRAINT) }
        let preserved = try await pool.read { try String.fetchOne($0, sql: "SELECT name FROM tags WHERE id = 'r01'") }
        precondition(preserved == "fixture")
        try await pool.write { try $0.execute(sql: "UPDATE tags SET name = 'committed' WHERE id = 'r01'") }
        let change = try await values.next()
        precondition(change == "committed")
        print("GRDB: v28 → v29, reopened database, preserved tag, rollback, commit and observation passed")
    }
}
