enum RideVoicePhrase {
    static func text(for content: RideVoiceCue.Content, russian: Bool) -> String {
        switch content {
        case .arrived:
            russian ? "Вы прибыли в пункт назначения" : "You have arrived at your destination"
        case let .turn(phase, turn, exit):
            switch phase {
            case .advance300: (russian ? "Через 300 метров, " : "In 300 meters, ") + turnText(turn, exit, russian)
            case .advance150: (russian ? "Через 150 метров, " : "In 150 meters, ") + turnText(turn, exit, russian)
            case .now: (russian ? "Сейчас, " : "Now, ") + turnText(turn, exit, russian)
            }
        }
    }

    private static let phrases: [RideRoute.Turn: (ru: String, en: String)] = [
        .straight: ("продолжайте движение прямо", "continue straight"),
        .slightLeft: ("плавный поворот налево", "bear left"),
        .slightRight: ("плавный поворот направо", "bear right"),
        .left: ("поворот налево", "turn left"), .right: ("поворот направо", "turn right"),
        .hardLeft: ("резкий поворот налево", "turn sharply left"),
        .hardRight: ("резкий поворот направо", "turn sharply right"),
        .forkLeft: ("на развилке держитесь левее", "keep left at the fork"),
        .forkRight: ("на развилке держитесь правее", "keep right at the fork"),
        .uturnLeft: ("развернитесь налево", "make a U-turn to the left"),
        .uturnRight: ("развернитесь направо", "make a U-turn to the right"),
        .enterRoundabout: ("въезжайте на круг", "enter the roundabout"),
        .leaveRoundabout: ("съезжайте с круга", "exit the roundabout"),
        .boardFerry: ("заезжайте на паром", "board the ferry"),
        .leaveFerry: ("съезжайте с парома", "leave the ferry"),
        .exitLeft: ("съезжайте налево", "take the exit on the left"),
        .exitRight: ("съезжайте направо", "take the exit on the right"),
        .waypoint: ("промежуточная точка", "pass the waypoint"),
        .arrive: ("вы прибыли", "you have arrived"), .finish: ("вы прибыли", "you have arrived"),
    ]

    private static func turnText(_ turn: RideRoute.Turn, _ exit: Int?, _ russian: Bool) -> String {
        if turn == .enterRoundabout, let exit, exit > 0 {
            return russian
                ? "въезжайте на круг, затем съезжайте на съезде номер \(exit)"
                : "enter the roundabout and take exit \(exit)"
        }
        if turn == .leaveRoundabout, let exit, exit > 0 {
            return russian ? "съезжайте с круга на съезде номер \(exit)" : "take exit \(exit) from the roundabout"
        }
        let phrase = phrases[turn]!
        return russian ? phrase.ru : phrase.en
    }
}
