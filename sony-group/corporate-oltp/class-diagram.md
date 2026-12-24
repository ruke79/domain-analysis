# クラス図 — 社内OLTPシステム

```mermaid
classDiagram
    class Company {
      +companyType
      +companyName
      +parentCompanyId
    }
    class Department {
      +deptName
      +parentDeptId
    }
    class DepartmentAssignment {
      +startDate
      +endDate
      +approvedBy
      +approvedAt
    }
    class Position {
      +positionName
      +gradeLevel
    }
    class PositionHistory {
      +startDate
      +endDate
      +changeReason
      +approvedBy
      +approvedAt
    }
    class Employee {
      +empName
      +hireDate
      +managerId
    }
    class Project {
      +titleName
      +platform
      +status
      +releaseDate
    }
    class ProjectAssignment {
      +role
      +allocationPct
      +startDate
      +endDate
    }
    class Service {
      +serviceName
      +serviceType
    }
    class Compensation {
      +effectiveDate
      +endDate
      +baseSalary
      +bonus
    }
    class Expense {
      +category
      +amount
      +expenseDate
    }
    class ApprovalDocument {
      +title
      +status
      +createdAt
    }
    class ApprovalStep {
      +stepOrder
      +status
      +approvedAt
      +comment
    }
    class FileAttachment {
      +fileName
      +mimeType
      +fileSize
      +storageType
      +storageKey
    }
    class Budget {
      +fiscalYear
      +amount
      +currency
    }
    class ExchangeRate {
      +currencyFrom
      +currencyTo
      +rate
      +effectiveDate
    }
    class Role {
      +roleName
    }
    class Permission {
      +resource
      +action
    }
    class EmployeePii {
      +address
      +bankAccount
      +nationalId
      +anonymizedAt
    }
    class AuditLog {
      +tableName
      +recordId
      +action
      +changedAt
      +oldValue
      +newValue
    }
    class PerformanceReview {
      +reviewPeriod
      +rating
      +comments
    }
    class BenefitProgram {
      +programName
      +fiscalYear
      +description
    }
    class BenefitProgramRule {
      +pointsAmount
    }
    class BenefitAllocation {
      +fiscalYear
      +allocatedPoints
      +expiresAt
    }
    class BenefitCatalogItem {
      +itemName
      +category
      +pointCost
    }
    class BenefitRedemption {
      +pointsUsed
      +redeemedAt
    }
    class TrainingSupport {
      +courseName
      +provider
      +requestedCost
      +approvedAmount
      +status
    }

    Company "1" --> "*" Department : 傘下に置く
    Department "0..1" --> "*" Department : 上位部署(self)
    Employee "1" --> "*" DepartmentAssignment : 所属履歴
    Department "1" --> "*" DepartmentAssignment : 受け取る
    Employee "1" --> "*" PositionHistory : 等級履歴
    Position "1" --> "*" PositionHistory : 付与される
    Employee "0..1" --> "*" Employee : 上長(self)
    Department "1" --> "*" Project : 遂行する
    Employee "1" --> "*" ProjectAssignment : アサインされる
    Project "1" --> "*" ProjectAssignment : 人員を受け取る
    Department "1" --> "*" Service : 運営する
    Employee "1" --> "*" Compensation : 給与履歴
    Employee "1" --> "*" Expense : 経費申請
    Department "0..1" --> "*" Expense : 費用帰属
    Project "0..1" --> "*" Expense : 費用帰属
    ApprovalDocument "0..1" --> "*" DepartmentAssignment : 根拠文書
    ApprovalDocument "0..1" --> "*" PositionHistory : 根拠文書
    ApprovalDocument "0..1" --> "*" Compensation : 根拠文書
    ApprovalDocument "0..1" --> "*" Expense : 根拠文書
    ApprovalDocument "1" --> "*" FileAttachment : 添付ファイル
    ApprovalDocument "1" --> "*" ApprovalStep : 決裁ステップ
    Department "0..1" --> "*" Budget : 予算編成
    Project "0..1" --> "*" Budget : 予算編成
    Role "1" --> "*" Permission : 権限付与(M-N)
    Employee "1" --> "*" Role : 役割履歴(M-N)
    Employee "1" --> "1" EmployeePii : 機微情報(1対1分離)
    Employee "1" --> "*" AuditLog : 変更者
    Employee "1" --> "*" PerformanceReview : 被評価者
    Employee "1" --> "*" PerformanceReview : 評価者(self)
    Project "0..1" --> "*" PerformanceReview : 評価対象プロジェクト
    BenefitProgram "1" --> "*" BenefitProgramRule : 等級別規則
    Position "1" --> "*" BenefitProgramRule : 適用対象等級
    BenefitProgram "1" --> "*" BenefitAllocation : 適用制度
    Employee "1" --> "*" BenefitAllocation : ポイント付与
    BenefitAllocation "1" --> "*" BenefitRedemption : 利用履歴
    BenefitCatalogItem "1" --> "*" BenefitRedemption : 購入される
    Employee "1" --> "*" TrainingSupport : 申請する
    ApprovalDocument "0..1" --> "*" TrainingSupport : 根拠文書
```

## 設計ポイント(関係決定の考慮事項)

### ① 組織階層をself-FKで? closure tableで?
`Department.parent_dept_id`のself-FKから始める。階層集計クエリが頻繁になればclosure tableを追加する。

### ② 所属履歴 — DepartmentAssignment
Employeeに直接dept_idを持たせず、`DepartmentAssignment(emp_id, dept_id, start_date, end_date)`を置く。
SCD(Slowly Changing Dimension) Type 2パターン。

### ③ 等級履歴を所属履歴と分離 — PositionHistory
部署異動と等級変更は**変更周期と承認主体が異なる**ため、`PositionHistory`を別テーブルにする。

### ③-1 HR担当者の視点 — 承認の追跡(approval trail)
`DepartmentAssignment`と`PositionHistory`の両方に`approved_by`/`approved_at`を持たせる。

### ④ ProjectAssignmentの多対多+期間
`allocation_pct`で「今四半期、タイトルAに60%、タイトルBに40%」を表現。期間重複は`EXCLUDE USING gist`等で防ぐ。

### ⑤ ServiceをProjectと同じテーブルに入れるか
ライフサイクルが異なる(タイトルは終了するがサービスは運用が続く)ため分離。

### ⑥ 報酬・経費支出・文書決裁の拡張
`Compensation`は等級変更なしの昇給があるため`PositionHistory`と分離。`Expense`は`department_id`/`project_id`
両方nullable FK。文書決裁は完全なポリモーフィックを避け、`ApprovalDocument`を決裁案件そのものとして置き、各テーブルに
`approval_doc_id` FKを持たせる。

### ⑦ 添付ファイルの保存 — DB内部 vs 外部オブジェクトストレージ
`FileAttachment`は`storage_type`/`storage_key`だけを持ち、実体はS3等に置く。`status`(pending/confirmed)で
アップロード確認前の孤児ファイルを防ぐ。

### ⑧ 予算 — Budget
`Budget(dept_id, project_id, fiscal_year, amount, currency)`で`Expense`合計と対照し予算超過を判定。

### ⑨ 多通貨 — ExchangeRate
合算時点の過去の為替レートを固定して使う必要があるため、`(通貨, 取引日)`で照会する参照テーブルとして置く。

### ⑩ セキュリティ — RBACと機微情報の分離
`Role`/`Permission`/`RolePermission`(M-N)で権限管理。`EmployeePii`を1:1分離し、法定保有期間後の匿名化を
`Employee`本体に影響させない。

### ⑪ 監査ログ — AuditLog(ここではポリモーフィックを許容する)
Approvalとは逆に、監査ログは事後フォレンジック用途なのでポリモーフィック(table_name, record_id)を許容する。

### ⑫ 人事評価 — PerformanceReview
評価者(reviewer_id)はEmployeeへのself-FKだが、直属の上長(manager_id)とは別概念。

### ⑬ 多段階決裁 — ApprovalStep
`ApprovalStep`で段階ごとの承認を記録し、`ApprovalDocument.status`は全段階承認時にtrueになる非正規化キャッシュとして残す。

### ⑭ 福利厚生ポイント — BenefitProgram / BenefitAllocation / BenefitRedemption
残ポイントはカラムで持たず`allocated_points - SUM(points_used)`で計算(append-only ledger)。制度自体も
`BenefitProgram`として年度ごとに積み増し、`BenefitAllocation.program_id`で逆引き可能にする。

### ⑮ 外部教育費支援 — TrainingSupport(既存の決裁・添付ファイルパターンを再利用)
事前承認・修了証提出という独自のライフサイクルを持つが、新しい決裁/添付テーブルは作らず`ApprovalDocument`/
`FileAttachment`を再利用する。

## DBテーブルマッピング(実装案)

| クラス | テーブル | 主な制約 |
|---|---|---|
| Company / Department / Employee | `companies`, `departments`, `employees` | |
| DepartmentAssignment / PositionHistory | `department_assignments`, `position_histories` | `end_date IS NULL`が現在値 |
| ApprovalDocument / ApprovalStep / FileAttachment | `approval_documents`, `approval_steps`, `file_attachments` | |
| Compensation / Expense / Budget / ExchangeRate | `compensations`, `expenses`, `budgets`, `exchange_rates` | |
| Role / Permission / EmployeeRole / EmployeePii | `roles`, `permissions`, `role_permissions`, `employee_roles`, `employee_piis` | PIIは1:1 |
| AuditLog / PerformanceReview | `audit_logs`, `performance_reviews` | AuditLogのみポリモーフィック |
| BenefitProgram / BenefitProgramRule / BenefitAllocation / BenefitCatalogItem / BenefitRedemption / TrainingSupport | `benefit_programs`, `benefit_program_rules`, `benefit_allocations`, `benefit_catalog_items`, `benefit_redemptions`, `training_supports` | 残ポイントはビューで導出 |
