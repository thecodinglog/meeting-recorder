import Foundation

/// 회의 창을 64×36 칸의 밝기로 줄인 값. 칸끼리 비교해 화면 변화를 싸게 판단한다.
struct SlideGrid: Equatable, Sendable {
    static let width = 64, height = 36
    static let count = width * height
    var cells: [UInt8]

    init(cells: [UInt8]) {
        precondition(cells.count == Self.count)
        self.cells = cells
    }

    /// BGRA 픽셀을 칸마다 평균 낸다. 가로세로 2픽셀 간격으로 표본을 뽑아도 칸 평균에는 충분하다.
    init?(bgra base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) {
        guard width >= Self.width, height >= Self.height, bytesPerRow >= width * 4 else { return nil }
        var sums = [UInt32](repeating: 0, count: Self.count)
        var counts = [UInt32](repeating: 0, count: Self.count)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        for y in stride(from: 0, to: height, by: 2) {
            let row = bytes + y * bytesPerRow
            let offset = y * Self.height / height * Self.width
            for x in stride(from: 0, to: width, by: 2) {
                let pixel = row + x * 4
                // B, G, R 순서. 사람 눈이 느끼는 밝기에 가깝게 섞는다.
                let luma = (UInt32(pixel[0]) * 29 + UInt32(pixel[1]) * 150 + UInt32(pixel[2]) * 77) >> 8
                let index = offset + x * Self.width / width
                sums[index] += luma
                counts[index] += 1
            }
        }
        cells = zip(sums, counts).map { UInt8($0 / max($1, 1)) }
    }
}

/// 화면이 멈췄고, 마지막으로 판단한 화면과 충분히 다를 때만 판단할 화면을 내놓는다.
/// 참가자 영상·타이머처럼 계속 바뀌는 칸은 따로 기억해 비교에서 뺀다.
struct SlideChangeDetector {
    /// 칸 밝기 차이가 이보다 크면 바뀐 칸
    static let cellThreshold = 18
    /// 프레임 사이에 이 비율보다 많이 바뀌면 화면이 움직이는 중
    static let motionFraction = 0.004
    /// 마지막으로 판단한 화면과 이 비율 이상 달라야 다시 판단한다.
    static let candidateFraction = 0.015
    /// 전환 효과와 스크롤이 끝나기를 기다리는 시간
    static let stableSeconds = 2.0
    /// 1초마다 줄어드는 비율. 3초 연속 바뀐 칸은 계속 바뀌는 칸으로 본다.
    static let decay: Float = 0.85
    static let volatileLevel: Float = 0.35

    private(set) var volatility = [Float](repeating: 0, count: SlideGrid.count)
    private var latest: SlideGrid?
    private var movedAt = 0.0
    private var updatedAt = 0.0
    private var evaluated: SlideGrid?

    var mask: [Bool] { volatility.map { $0 >= Self.volatileLevel } }

    /// 계속 바뀌는 칸을 뺀 나머지 중 바뀐 칸의 비율
    static func changed(_ a: SlideGrid, _ b: SlideGrid, mask: [Bool]) -> Double {
        var changed = 0, total = 0
        for index in 0..<SlideGrid.count where !mask[index] {
            total += 1
            if abs(Int(a.cells[index]) - Int(b.cells[index])) > cellThreshold { changed += 1 }
        }
        return total == 0 ? 0 : Double(changed) / Double(total)
    }

    mutating func observe(_ grid: SlideGrid, at time: Double) {
        guard let previous = latest else {
            latest = grid
            movedAt = time
            updatedAt = time
            return
        }
        // 이번 프레임은 아래에서 한 번 반영하므로 그 앞의 빈 시간만 줄인다.
        settle(to: time - 1)
        let mask = self.mask
        for index in 0..<SlideGrid.count {
            let moved = abs(Int(previous.cells[index]) - Int(grid.cells[index])) > Self.cellThreshold
            volatility[index] = volatility[index] * Self.decay + (moved ? 1 - Self.decay : 0)
        }
        updatedAt = max(updatedAt, time)
        if Self.changed(previous, grid, mask: mask) > Self.motionFraction { movedAt = time }
        latest = grid
    }

    /// 화면이 바뀌지 않으면 프레임이 오지 않으므로 지난 시간만큼 줄인다.
    private mutating func settle(to time: Double) {
        let steps = Int(time - updatedAt)
        guard steps > 0 else { return }
        let factor = pow(Self.decay, Float(steps))
        for index in volatility.indices { volatility[index] *= factor }
        updatedAt += Double(steps)
    }

    func stillFor(at time: Double) -> Double { latest == nil ? 0 : max(0, time - movedAt) }

    mutating func candidate(at time: Double) -> SlideGrid? {
        settle(to: time)
        guard let latest, time - movedAt >= Self.stableSeconds else { return nil }
        if let evaluated, Self.changed(evaluated, latest, mask: mask) < Self.candidateFraction { return nil }
        return latest
    }

    mutating func markEvaluated(_ grid: SlideGrid) { evaluated = grid }
}

/// Vision이 읽은 화면 내용
struct SlideContent: Equatable, Sendable {
    var words: Set<String>
    /// 화면에서 크게 보이는 얼굴 수
    var faces: Int
    /// 계속 바뀌는(영상) 칸의 비율
    var video: Double

    /// 소문자로 바꾸고 글자·숫자가 아닌 것으로 나눈다. 한 글자 낱말은 기호나 오인식일 때가 많아 뺀다.
    static func words(in lines: [String]) -> Set<String> {
        var words = Set<String>()
        for line in lines {
            for word in line.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            where word.count >= 2 || word.contains(where: \.isNumber) {
                words.insert(String(word))
            }
        }
        return words
    }
}

enum SlideDecision: Equatable, Sendable { case add, replace, skip }

/// 직전에 저장한 화면과 비교해 새로 저장할지 정한다.
enum SlideJudge {
    /// 이보다 낱말이 적으면 그림 위주의 화면으로 본다.
    static let minWords = 4
    /// 낱말이 이보다 덜 겹치면 다른 슬라이드
    static let newSlideSimilarity = 0.6
    static let sameSlideSimilarity = 0.85
    /// 이전 낱말이 이만큼 남아 있고 낱말이 늘었으면 항목이 하나씩 나타나는 슬라이드
    static let buildContainment = 0.9
    /// 그림 위주 화면의 feature print 거리 기준. 다른 사진끼리 0.26 안팎, 글자 화면과 그림 화면은 0.9 안팎이다.
    static let imageDistance: Float = 0.18

    /// 판단과 그 이유. 이유는 앱 화면과 로그에 그대로 보여 준다.
    struct Verdict: Equatable, Sendable {
        let decision: SlideDecision
        let reason: String
        var detail = ""
    }

    static func decide(previous: SlideContent?, current: SlideContent, distance: Float?, canReplace: Bool) -> SlideDecision {
        evaluate(previous: previous, current: current, distance: distance, canReplace: canReplace).decision
    }

    static func evaluate(previous: SlideContent?, current: SlideContent, distance: Float?, canReplace: Bool) -> Verdict {
        // 화면 공유가 끝나 참가자 영상만 보이는 화면
        if current.words.count < 8, current.faces >= 2 || current.video >= 0.5 {
            return Verdict(decision: .skip, reason: "참가자 화면")
        }
        if current.words.count < minWords, current.faces > 0 { return Verdict(decision: .skip, reason: "발표자 영상") }
        guard let previous else { return Verdict(decision: .add, reason: "첫 화면") }
        if previous.words.count >= minWords, current.words.count >= minWords {
            let common = previous.words.intersection(current.words).count
            let similarity = Double(common) / Double(previous.words.union(current.words).count)
            let containment = Double(common) / Double(previous.words.count)
            let detail = String(format: "낱말 겹침 %.0f%%", similarity * 100)
            if containment >= buildContainment, current.words.count > previous.words.count {
                // 마지막 상태만 남긴다. 바꿀 수 없으면 충분히 달라졌을 때만 새로 저장한다.
                if canReplace { return Verdict(decision: .replace, reason: "항목 추가", detail: detail) }
                return similarity < sameSlideSimilarity ? Verdict(decision: .add, reason: "항목 추가", detail: detail)
                    : Verdict(decision: .skip, reason: "조금 바뀜", detail: detail)
            }
            return similarity < newSlideSimilarity ? Verdict(decision: .add, reason: "새 슬라이드", detail: detail)
                : Verdict(decision: .skip, reason: "같은 슬라이드", detail: detail)
        }
        guard let distance else { return Verdict(decision: .skip, reason: "비교 불가") }
        let detail = String(format: "그림 거리 %.2f", distance)
        return distance >= imageDistance ? Verdict(decision: .add, reason: "그림 바뀜", detail: detail)
            : Verdict(decision: .skip, reason: "같은 그림", detail: detail)
    }
}
