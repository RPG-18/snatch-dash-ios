#if DEBUG
    import SwiftUI
    import ThorMapKit

    struct AcceptanceRideControls: View {
        let run: AcceptanceRunModel
        let snapshot: DashConnectionSnapshot
        @State private var map = false
        @State private var probeClear = false
        @State private var latitude = ""
        @State private var longitude = ""
        @State private var guidance = RideNavigation.Guidance.idle
        @State private var message: String?
        @State private var standGoal: GeoPoint?

        var body: some View {
            if run.ride.phase == .idle {
                Section("Диагностическая поездка") {
                    if run.stand != nil {
                        Text("Тестовая поездка: маршрут и положение задаются вручную; голос и кодирование штатные.")
                            .foregroundStyle(.secondary)
                    } else {
                        Toggle("Карта PMTiles", isOn: $map)
                            .accessibilityIdentifier("acceptanceRideMap")
                        Toggle("Проверить очистку карточки K1G", isOn: $probeClear)
                            .accessibilityIdentifier("acceptanceRideClearProbe")
                        Text("Эксперимент: пустое название без манёвра и ETA. Проверьте результат на приборке")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            RideSection(ride: run.ride, canStart: run.canStartRide(with: snapshot)) {
                message = nil
                standGoal = nil
                run.startRide(with: snapshot, map: map, probeClear: probeClear)
            }
            if run.ride.phase == .active { routeControls }
        }

        private var routeControls: some View {
            Section("Диагностический маршрут") {
                if let stand = run.stand {
                    standControls(stand)
                } else {
                    TextField("Широта цели", text: $latitude).keyboardType(.numbersAndPunctuation)
                    TextField("Долгота цели", text: $longitude).keyboardType(.numbersAndPunctuation)
                    Button("Запросить варианты") { requestRoutes() }
                }
                switch guidance {
                case .awaitingPosition: ProgressView("Ожидание геопозиции")
                case .requesting, .preparing, .rerouting: ProgressView("Подготовка маршрута")
                case .choosing(let choices):
                    ForEach(choices.routes.indices, id: \.self) { index in
                        let route = choices.routes[index]
                        Button {
                            run.ride.navigate(.select(request: choices.request, index: index))
                        } label: {
                            VStack(alignment: .leading) {
                                Text("Вариант \(index + 1)")
                                Text(
                                    "\(route.providerMeters.formatted(.number.precision(.fractionLength(0)))) м"
                                        + " • \(route.secondsWithTraffic.formatted(.number.precision(.fractionLength(0)))) с"
                                )
                                .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("acceptanceRoute-\(index)")
                    }
                    .id(choices.request)
                case .following: Text("Ведение активно")
                case .unavailable(_, let rerouting):
                    if rerouting {
                        Text("Ожидание автоматического перестроения")
                    } else {
                        Text("Маршрут недоступен")
                        Button("Повторить запрос") { run.ride.navigate(.retry) }
                    }
                default: Text("Свободная поездка")
                }
                if guidance.mode != .idle && guidance.mode != .freeRide && guidance.mode != .arrived {
                    Button("Отменить ведение", role: .destructive) {
                        run.ride.navigate(.cancel)
                        message = "Ведение отменено"
                    }
                    .accessibilityIdentifier("acceptanceCancelGuidance")
                }
                if let message { Text(message).foregroundStyle(.secondary) }
            }
            .task {
                guard let updates = await run.ride.navigationUpdates() else { return }
                for await update in updates {
                    guidance = update
                    if case .arrived = update { message = "Прибытие подтверждено" }
                }
            }
        }

        @ViewBuilder
        private func standControls(_ stand: RideDiagnosticStand) -> some View {
            Button("Запросить путь направо") { requestStandRoute(to: RideDiagnosticStand.right) }
                .accessibilityIdentifier("standRouteRight")
            Button("Запросить путь налево") { requestStandRoute(to: RideDiagnosticStand.left) }
                .accessibilityIdentifier("standRouteLeft")
            Button("Положение: старт") { stand.move(to: RideDiagnosticStand.origin) }
            Button("Положение: перед поворотом") { stand.move(to: RideDiagnosticStand.approach) }
                .accessibilityIdentifier("standApproach")
            if let standGoal, guidance.mode == .following {
                Button("Положение: финиш") { stand.move(to: standGoal) }
                    .accessibilityIdentifier("standArrival")
            }
        }

        private func requestStandRoute(to goal: GeoPoint) {
            standGoal = goal
            message = nil
            run.ride.navigate(.setDestination(goal))
        }

        private func requestRoutes() {
            func coordinate(_ text: String) -> Double? {
                Double(text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "."))
            }
            guard let lat = coordinate(latitude), let lon = coordinate(longitude),
                (-90...90).contains(lat), (-180...180).contains(lon)
            else {
                message = "Введите широту от −90 до 90 и долготу от −180 до 180."
                return
            }
            message = nil
            run.ride.navigate(.setDestination(GeoPoint(latitude: lat, longitude: lon)))
        }
    }
#endif
