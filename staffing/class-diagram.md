# クラス図 — 人材派遣

```mermaid
classDiagram
  class Client {
    +name
  }
  class Workplace {
    +name
  }
  class OrgUnit {
    +name
  }
  class LimitNotice {
    +limitDate
    +receivedAt
  }
  class OpinionHearing {
    +currentLimit
    +newLimit
    +heardOn
    +opinionFrom
    +objected
    +explainedOn
  }
  class IndividualContract {
    +concludedAt
  }
  class Worker {
    +name
    +birthDate
  }
  class Employment {
    +term
    +indefinite
  }
  class Assignment {
    +term
    +jobExemption
    +exemptionBasis
    +billRate
    +payRate
    +countedTerms() DateRange[]
  }
  class WorkRecord {
    +workDate
    +minutes
    +approvedBy
  }
  Client "1" *-- "1..*" Workplace : 事業所
  Workplace "1" *-- "1..*" OrgUnit : 組織単位
  Workplace "1" --> "*" LimitNotice : 抵触日の通知
  Workplace "1" --> "*" OpinionHearing : 延長の手続き
  LimitNotice "1" --> "0..1" IndividualContract : 契約ごとに1通
  IndividualContract "1" *-- "1..*" Assignment : 派遣する人
  OrgUnit "1" --> "*" Assignment : 就業場所
  Worker "1" *-- "1..*" Employment : 雇用契約
  Worker "1" --> "*" Assignment : 就業
  Assignment "1" *-- "*" WorkRecord : 日ごとの実績
```

**設計ポイント**

- **抵触日を `Assignment` の列に持たない。** 個人単位の抵触日は、他の派遣が増えたり、雇用形態が変わったりすると動く。
  列に写すと更新漏れが違反に直結するので、毎回計算する。
- **事業所単位の抵触日は、計算値ではなく通知を正とする。** 他社からの受け入れを自社は知りえないためである。
  自社の履歴から計算した値は、通知を疑うための参考にだけ使う。
- **例外を二つに分ける。** 人による例外は雇用と生年月日から導けるので入力させない。
  入力させると、60歳になった日や無期雇用に変わった日に誰かが直さなければならない。業務による例外は、根拠とともに記録する。
- 1件の派遣の途中で例外に変わることがあるので、「対象か対象外か」ではなく**対象になる期間**を求める。
