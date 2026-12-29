#if DEBUG
    import Foundation

    struct AcceptanceEvaluation {
        struct Attempt: Identifiable {
            let criterion: AcceptanceCriterion
            let id: UUID
            let rows: [AcceptanceEvent]
            let result: AcceptanceStatus
            let missing: [String]
        }

        let snapshot: AcceptanceJournal.Snapshot

        var environment: AcceptanceEvent.Details.Environment? { snapshot.events.first?.details.environment }

        func attempts(for criterion: AcceptanceCriterion) -> [Attempt] {
            let rows = snapshot.events.filter { $0.taskIDs.contains(criterion.rawValue) }
            return rows.filter { $0.event == AcceptanceFact.attemptStarted.rawValue }.compactMap { start in
                guard let id = start.attemptID else { return nil }
                let scoped = rows.filter { $0.attemptID == id }.filter { row in
                    row.event != AcceptanceFact.traffic.rawValue
                        || (row.details.counts["firstMs"] ?? -1) >= start.elapsedMs
                }
                let window = Window(rows: scoped)
                let missing = missing(for: criterion, window: window, start: start)
                let signing = window.all(.signing).last?.details.signing
                let deniedSigning = criterion == .signing && signing.map(Self.signingDenied) == true
                let status: AcceptanceStatus
                if window.all(.observation).contains(where: {
                    $0.details.codes["mark"] == AcceptanceMark.negative.rawValue
                        && (!criterion.isLock || $0.details.counts["check"] == 0)
                }) {
                    status = .failed
                } else if window.has(.blocker) || deniedSigning {
                    status = .blocked
                } else {
                    status = missing.isEmpty ? .passed : .incomplete
                }
                return Attempt(criterion: criterion, id: id, rows: scoped, result: status, missing: missing)
            }
        }

        private static func signingDenied(_ value: AcceptanceSigning) -> Bool {
            [value.hotspotConfiguration, value.wifiInfo, value.multicast].contains {
                $0.signature == false || $0.profile == false
            } || value.usageDescriptionPresent == false
        }

        private func missing(for criterion: AcceptanceCriterion, window: Window, start: AcceptanceEvent) -> [String] {
            var missing = window.machineRequirements(for: criterion)
            if environment?.isSimulator != false { missing.append("Физический iPhone") }
            if environment?.isStand == true { missing.append("Локальный стенд — аппаратный результат недоступен") }
            if criterion != .signing,
                environment?.dashModel.isEmpty != false || environment?.dashFirmware.isEmpty != false
            {
                missing.append("Модель и прошивка физического дэша")
            }
            if snapshot.status == .interrupted { missing.append("Прогон прерван без штатного завершения") }
            if snapshot.hasEvidenceLoss { missing.append("В журнале есть потеря свидетельств") }
            if criterion == .encoding,
                snapshot.events.last(where: { $0.seq < start.seq && $0.event == AcceptanceFact.signing.rawValue })?
                    .details.signing?.isConfirmed != true
            {
                missing.append("Подтверждённая подпись установленной сборки до начала попытки")
            }
            for (index, label) in criterion.observations.enumerated() {
                let mark = window.marks[Int64(index)]
                // Launch without a debugger is never an unknown outcome. Other lock observations can be negative/unknown.
                if mark != .confirmed && !(criterion.isLock && index > 0 && (mark == .negative || mark == .unknown)) {
                    missing.append(label)
                }
            }
            if !criterion.observations.isEmpty,
                !window.all(.observation).contains(where: {
                    $0.details.observation?.note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                })
            {
                missing.append("Запись о том, что фактически наблюдал оператор")
            }
            return missing
        }
    }

    private struct Window {
        let rows: [AcceptanceEvent]

        func all(_ fact: AcceptanceFact) -> [AcceptanceEvent] { rows.filter { $0.event == fact.rawValue } }
        func has(_ fact: AcceptanceFact) -> Bool { rows.contains { $0.event == fact.rawValue } }

        var marks: [Int64: AcceptanceMark] {
            var result: [Int64: AcceptanceMark] = [:]
            for row in all(.observation) {
                guard let index = row.details.counts["check"], let code = row.details.codes["mark"] else { continue }
                result[index] = AcceptanceMark(rawValue: code)
            }
            return result
        }

        func machineRequirements(for criterion: AcceptanceCriterion) -> [String] {
            var needs: [String] = []
            func require(_ value: Bool, _ label: String) { if !value { needs.append(label) } }
            switch criterion {
            case .signing:
                require(
                    all(.signing).last?.details.signing?.isConfirmed == true,
                    "Три пары, описание и подтверждение установки проверенного артефакта")
            case .link:
                let unconfirmed = all(.linkUnconfirmed).first
                let session = readySessions.first { ready in
                    guard let unconfirmed, unconfirmed.seq < ready.seq else { return false }
                    return traffic(session: ready.sessionID, after: ready, key: "controlRX")
                        && all(.linkChanged).contains { $0.sessionID == ready.sessionID && $0.seq > ready.seq }
                        && all(.sessionClosed).contains { $0.sessionID == ready.sessionID && $0.seq > ready.seq }
                }
                require(
                    session != nil,
                    "Неподтверждённая сеть → ready и RX на целевой → смена link и закрытие той же сессии")
            case .permissions:
                require(has(.joinRequested) && has(.joinSucceeded), "Вызов системного join и результат")
                require(
                    readySessions.contains { ready in
                        all(.disconnectRequested).contains { $0.sessionID == ready.sessionID && $0.seq > ready.seq }
                            && all(.sessionClosed).contains { $0.sessionID == ready.sessionID && $0.seq > ready.seq }
                    }, "Nav-entry/ready → Disconnect → закрытие сессии")
                require(ordered(.foreground, .connectRequested), "Новый Connect после foreground")
            case .control:
                require(
                    readySessions.contains { ready in
                        guard let session = ready.sessionID else { return false }
                        return button(session: session, after: ready) && covers(session: session, after: ready)
                            && replaced(after: .disconnectRequested, session: session)
                    }, "Nav-entry/ready, ACK кнопки, завершённые A → B → очистка и новая сессия после Disconnect")
            case .fixture:
                require(
                    concurrent(on: .fixtureStarted),
                    "Один поток эталона и одна сессия: RTP, ACK и завершённый JPEG с control в окне RTP")
            case .recovery:
                require(liveRecovery(cause: .linkChanged), "Потеря Wi-Fi, закрытие сессии и новый живой поток")
                require(
                    liveRecovery(cause: .disconnectRequested), "Disconnect, закрытие и новый живой поток после Connect")
                let retries = all(.retry).compactMap { $0.details.counts["retry"] }
                require(
                    has(.retryExhausted) && retries.suffix(4).elementsEqual([1, 2, 3, 4]),
                    "Исчерпан бюджет K1G на доступном Wi-Fi: 1–4 повтора")
                let probe = all(.wan).last
                require(validProbe(probe), "Отдельный результат HTTPS или отметка об отсутствии SIM")
            case .lockNetwork, .lockLive:
                let marker = all(.locking).last
                require(ordered(.locking, .background, .foreground), "Маркер блокировки, фон и возврат")
                require(
                    all(.foregroundCheck).contains { $0.seq > (marker?.seq ?? Int.max) }
                        || all(.sessionClosed).contains { $0.seq > (marker?.seq ?? Int.max) },
                    "Результат проверки сессии после блокировки")
                let source: [AcceptanceFact] =
                    criterion == .lockLive ? [.liveStarted] : [.liveStarted, .fixtureStarted]
                require(
                    source.contains { fact in all(fact).contains { $0.seq < (marker?.seq ?? 0) } },
                    "Запуск нужного видеопотока до блокировки")
            case .encoding:
                require(
                    all(.liveStarted).contains { start in encoded(start) },
                    "Измерены SPS, 526×300, IDR и окна idle/moving на одном живом потоке")
                require(
                    all(.sceneRequested).contains { $0.details.codes["scene"] == "detailed" },
                    "Запрошена детализированная сцена")
            case .live:
                require(concurrent(on: .liveStarted), "Одновременно живой RTP, ACK, JPEG и control")
                require(
                    all(.liveStarted).contains { first in
                        all(.liveStopped).contains { stop in
                            matches(stop, first) && stop.seq > first.seq
                                && all(.liveStarted).contains {
                                    $0.seq > stop.seq && $0.sessionID == first.sessionID
                                        && $0.streamID != first.streamID
                                }
                        }
                    }, "Stop/Start: новый живой поток без отключения control")
                require(liveRecovery(cause: .disconnectRequested), "Disconnect/Reconnect: новая сессия и новый поток")
                require(liveRecovery(cause: .linkChanged), "Потеря Wi-Fi: закрытие, новая сессия и новый поток")
            }
            return needs
        }

        private var readySessions: [AcceptanceEvent] {
            all(.ready).filter { ready in
                guard let id = ready.sessionID, let open = all(.sessionOpened).first(where: { $0.sessionID == id })
                else { return false }
                return all(.navEntryCompleted).contains {
                    $0.sessionID == id && open.seq < $0.seq && $0.seq < ready.seq
                }
            }
        }

        private func ordered(_ facts: AcceptanceFact...) -> Bool {
            var cursor = 0
            for fact in facts {
                guard let next = all(fact).first(where: { $0.seq > cursor }) else { return false }
                cursor = next.seq
            }
            return true
        }

        private func traffic(session: UUID?, after start: AcceptanceEvent, key: String) -> Bool {
            all(.traffic).contains {
                $0.sessionID == session && ($0.details.counts["firstMs"] ?? -1) >= start.elapsedMs
                    && ($0.details.counts[key] ?? 0) > 0
            }
        }

        private func button(session: UUID, after start: AcceptanceEvent) -> Bool {
            all(.buttonAcknowledged).contains { ack in
                ack.sessionID == session
                    && all(.buttonReceived).contains {
                        $0.sessionID == session && $0.details.counts["code"] == ack.details.counts["code"]
                            && start.seq < $0.seq && $0.seq < ack.seq
                    }
            }
        }

        private func requested(_ completion: AcceptanceEvent, after seq: Int) -> Bool {
            all(.artworkRequested).contains {
                $0.sessionID == completion.sessionID
                    && $0.details.counts["revision"] == completion.details.counts["revision"] && seq < $0.seq
                    && $0.seq < completion.seq
            }
        }

        private func covers(session: UUID, after start: AcceptanceEvent) -> Bool {
            var cursor = start.seq
            for item in ["a", "b", "clear"] {
                guard
                    let next = all(.artworkCompleted).first(where: {
                        $0.sessionID == session && $0.details.codes["cover"] == item && requested($0, after: cursor)
                    })
                else { return false }
                cursor = next.seq
            }
            return true
        }

        private func matches(_ row: AcceptanceEvent, _ start: AcceptanceEvent) -> Bool {
            row.sessionID != nil && row.streamID != nil && row.sessionID == start.sessionID
                && row.streamID == start.streamID
        }

        private func concurrent(on fact: AcceptanceFact) -> Bool {
            all(fact).contains { start in
                guard let id = start.sessionID, button(session: id, after: start) else { return false }
                let buckets = all(.traffic).filter { matches($0, start) && ($0.details.counts["rtpTX"] ?? 0) > 0 }
                func hasRTP(around event: AcceptanceEvent) -> Bool {
                    buckets.contains {
                        guard let first = $0.details.counts["firstMs"], let last = $0.details.counts["lastMs"] else {
                            return false
                        }
                        return first >= start.elapsedMs && first <= event.elapsedMs + 500
                            && last >= event.elapsedMs - 500 && ($0.details.counts["controlTX"] ?? 0) > 0
                    }
                }
                return all(.buttonAcknowledged).contains {
                    matches($0, start) && $0.seq > start.seq && hasRTP(around: $0)
                }
                    && all(.artworkCompleted).contains {
                        matches($0, start) && ["a", "b"].contains($0.details.codes["cover"])
                            && requested($0, after: start.seq) && hasRTP(around: $0)
                    }
            }
        }

        private func replaced(after cause: AcceptanceFact, session: UUID) -> Bool {
            all(cause).contains { boundary in
                boundary.sessionID == session
                    && all(.sessionClosed).contains { closed in
                        closed.sessionID == session && closed.seq > boundary.seq
                            && readySessions.contains { ready in
                                ready.sessionID != session && ready.seq > closed.seq
                                    && all(.sessionOpening).contains { opening in
                                        opening.sessionID == ready.sessionID && opening.seq > closed.seq
                                    }
                            }
                    }
            }
        }

        private func liveRecovery(cause: AcceptanceFact) -> Bool {
            all(.liveStarted).contains { first in
                guard let session = first.sessionID, replaced(after: cause, session: session) else { return false }
                return all(cause).contains { boundary in
                    boundary.sessionID == session && boundary.seq > first.seq
                        && all(.sessionClosed).contains { close in
                            close.sessionID == session && close.seq > boundary.seq
                                && all(.liveStarted).contains { candidate in
                                    candidate.seq > close.seq && candidate.streamID != first.streamID
                                        && candidate.sessionID != session
                                        && readySessions.contains {
                                            $0.seq > close.seq && $0.seq < candidate.seq
                                                && $0.sessionID == candidate.sessionID
                                        }
                                }
                        }
                }
            }
        }

        private func encoded(_ start: AcceptanceEvent) -> Bool {
            let samples = all(.encodedSample).filter { matches($0, start) && $0.details.flags["partial"] == false }
            let profiles = all(.requestedProfile).filter { matches($0, start) }
            return all(.codecFormat).contains {
                matches($0, start) && $0.details.counts["profileIDC"] == 66 && $0.details.counts["levelIDC"] != nil
                    && $0.details.counts["width"] == 526 && $0.details.counts["height"] == 300
            } && all(.encodedSample).contains { matches($0, start) && ($0.details.counts["idr"] ?? 0) > 0 }
                && [2, 4].allSatisfy { fps in
                    samples.contains { sample in
                        guard let pts = sample.details.counts["firstPTSMs"],
                            let last = sample.details.counts["lastPTSMs"],
                            sample.details.measurements["fps"] != nil, sample.details.measurements["bitrate"] != nil
                        else { return false }
                        let profile = profiles.last { ($0.details.counts["ptsMs"] ?? Int64.max) <= pts }
                        return profile?.details.counts["fps"] == Int64(fps)
                            && !profiles.contains {
                                guard let boundary = $0.details.counts["ptsMs"] else { return false }
                                return pts < boundary && boundary <= last
                            }
                    }
                }
        }

        private func validProbe(_ event: AcceptanceEvent?) -> Bool {
            guard let event, let probe = event.details.wan else { return false }
            switch probe {
            case .simUnavailable: return true
            case .failure(let code, _, _) where code == .cancelled: return false
            default:
                return readySessions.contains { ready in
                    ready.seq < event.seq && traffic(session: ready.sessionID, after: ready, key: "controlRX")
                        && !all(.sessionClosed).contains { $0.sessionID == ready.sessionID && $0.seq < event.seq }
                }
            }
        }
    }
#endif
