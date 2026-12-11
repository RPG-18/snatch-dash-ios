#if DEBUG
    import Foundation

    enum AcceptanceReport {
        static func render(_ snapshot: AcceptanceJournal.Snapshot) -> String {
            let evaluation = AcceptanceEvaluation(snapshot: snapshot)
            let status =
                switch snapshot.status {
                case .active: "активен, снимок до указанного seq"
                case .finished: "завершён"
                case .interrupted: "прерван"
                }
            var lines = [
                "# Аппаратная приёмка Snatch Dash", "",
                "Прогон `\(snapshot.runID)`; \(status). Последняя запись: **seq \(snapshot.lastSeq)**.",
                "Материал для ревью. Локальная отправка не доказывает доставку или изображение на дэше. Чекбоксы OpenSpec не изменены.",
            ]
            if let env = evaluation.environment {
                lines += [
                    "", "## Окружение (seq \(snapshot.events.first?.seq ?? 0))",
                    "- Приложение: \(env.appVersion) (\(env.build)), \(env.bundleID)",
                    "- \(env.isSimulator ? "Симулятор — аппаратный pass недоступен" : "Физическое устройство"): \(env.hardwareModel), iOS \(env.osVersion)",
                    "- Дэш: \(safe(env.dashModel)); прошивка: \(safe(env.dashFirmware))",
                    "- SIM: \(safe(env.sim)); условия: \(safe(env.conditions))",
                ]
            }
            if snapshot.hasEvidenceLoss { lines.append("- Потеря свидетельств: положительный вердикт недоступен.") }
            for criterion in AcceptanceCriterion.allCases {
                let attempts = evaluation.attempts(for: criterion)
                lines += ["", "## \(criterion.rawValue) — \(criterion.title)", "Ожидаемое: \(criterion.instruction)"]
                if attempts.isEmpty { lines.append("Результат: \(AcceptanceStatus.notRun.title).") }
                for attempt in attempts { append(attempt, to: &lines) }
            }
            return lines.joined(separator: "\n") + "\n"
        }

        private static func append(_ attempt: AcceptanceEvaluation.Attempt, to lines: inout [String]) {
            guard let first = attempt.rows.first, let last = attempt.rows.last else { return }
            lines += [
                "", "### Попытка `\(attempt.id)` — \(attempt.result.title) (`\(attempt.result.rawValue)`)",
                "Интервал: \(utc(first.utc)) — \(utc(last.utc)); \(first.elapsedMs)–\(last.elapsedMs) мс процесса; seq \(first.seq)–\(last.seq).",
            ]
            if !attempt.missing.isEmpty { lines.append("Не хватает: \(attempt.missing.joined(separator: "; ")).") }
            lines.append("\n**Факты приложения:**")
            let machine = attempt.rows.filter {
                $0.source == .app && $0.event != AcceptanceFact.sceneRequested.rawValue
            }
            lines += machine.isEmpty ? ["- Не записаны."] : machine.map { "- \(describe($0))" }
            lines.append("\n**Оператор / внешний источник:**")
            let operatorRows = attempt.rows.filter {
                $0.source != .app || $0.event == AcceptanceFact.sceneRequested.rawValue
            }
            lines += operatorRows.map { "- \(describe($0, criterion: attempt.criterion))" }
            if attempt.criterion == .lockLive {
                lines += ["", "**Абзац для README (действие ревьюера: перенести после сверки):**"]
                let notes = attempt.rows.compactMap { $0.details.observation?.note }.map(safe)
                lines.append(
                    "Блокировка iPhone без отладчика, живой поток. Итог наблюдения: \(attempt.result.title). "
                        + (notes.isEmpty ? "Наблюдения не записаны. " : notes.joined(separator: "; ") + ". ")
                        + "Записи seq \(first.seq)–\(last.seq). Непрерывное фоновое исполнение не подтверждено этим экспериментом."
                )
            }
        }

        static func describe(_ row: AcceptanceEvent, criterion: AcceptanceCriterion? = nil) -> String {
            var fields: [String] = []
            if let id = row.sessionID { fields.append("сессия \(id.uuidString.prefix(8))") }
            if let id = row.streamID { fields.append("поток \(id.uuidString.prefix(8))") }
            if let observation = row.details.observation {
                if let note = observation.note, !note.isEmpty { fields.append("наблюдение: \(safe(note))") }
                if let reason = observation.reason, !reason.isEmpty { fields.append("блокер: \(safe(reason))") }
            }
            if let criterion, let index = row.details.counts["check"],
                criterion.observations.indices.contains(Int(index)),
                let code = row.details.codes["mark"], let mark = AcceptanceMark(rawValue: code)
            {
                fields.append("\(criterion.observations[Int(index)]): \(mark.title)")
            }
            fields += row.details.flags.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }
            fields += row.details.counts.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }
            fields += row.details.measurements.sorted(by: { $0.key < $1.key }).map {
                "\($0.key)=\(String(format: "%.2f", $0.value))"
            }
            fields += row.details.codes.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }
            if let signing = row.details.signing { fields.append(signingDescription(signing)) }
            if let wan = row.details.wan { fields.append(wanDescription(wan)) }
            let label = row.event == AcceptanceFact.traffic.rawValue ? "Обмен (локальные UDP)" : row.event
            return "seq \(row.seq), +\(row.elapsedMs) мс — \(label)"
                + (fields.isEmpty ? "" : ": " + fields.joined(separator: "; "))
        }

        private static func signingDescription(_ value: AcceptanceSigning) -> String {
            func present(_ found: Bool?) -> String { found.map { $0 ? "да" : "нет" } ?? "не проверено" }
            func pair(_ value: AcceptanceSigning.EntitlementPair) -> String {
                "\(present(value.signature))/\(present(value.profile))"
            }
            return "подпись/профиль: Hotspot \(pair(value.hotspotConfiguration)), Wi-Fi \(pair(value.wifiInfo)), "
                + "multicast \(pair(value.multicast)); Local Network \(present(value.usageDescriptionPresent)); "
                + "артефакт \(value.artifactID?.rawValue ?? "не указан"), установка \(present(value.installedArtifactConfirmed))"
        }

        private static func wanDescription(_ value: AcceptanceWAN.Result) -> String {
            switch value {
            case .simUnavailable: "SIM недоступна, WAN не запрошен"
            case .success(let status, let ms): "HTTPS \(status), \(ms) мс; интерфейс не установлен этой пробой"
            case .failure(let code, let status, let ms):
                "HTTPS: \(code.rawValue), статус \(status.map(String.init) ?? "нет"), \(ms) мс"
            }
        }

        private static func safe(_ input: String) -> String {
            input.split(whereSeparator: \.isNewline).joined(separator: " ")
        }

        private static func utc(_ timestamp: Date) -> String { timestamp.ISO8601Format() }
    }
#endif
