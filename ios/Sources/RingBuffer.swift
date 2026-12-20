import Foundation
import os

/// 线程安全的立体声环形缓冲。网络线程写入，音频渲染线程读出。
/// - 缓冲不足 target 时先攒着（输出静音），攒够了再放，避免断断续续。
/// - 缓冲比 target 多出一截时（网络卡完一下子涌来、或对方时钟比手机快），稍微放快一点把多余的慢慢吃掉，
///   让延迟回到 target；多得超过上限就直接丢掉旧数据。
final class RingBuffer {
    private let capacity: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var readIdx = 0
    private var count = 0
    private var buffering = true
    private var targetFrames: Int
    private var headroomFrames: Int
    /// 系统一次要的帧数的 1.5 倍：缓冲至少要有这么多才够放一次，目标比它小也按它算
    private var floorFrames = 0
    /// 每隔这么多帧看一次「这段时间缓冲最少剩多少」
    private var windowFrames = 12_000
    private var windowCount = 0
    private var windowMin = Int.max
    /// 还要追回多少帧
    private var skipBudget = 0
    /// 追的时候放快多少（0.01 = 快 1%）
    private var speedup: Float = 0.01
    private var _underruns = 0
    private var _drops = 0
    private var _renderCalls = 0
    private var _peak: Float = 0

    /// 自上次读取以来收到的声音峰值（0~1），给音量动画用
    func takePeak() -> Float {
        os_unfair_lock_lock(lock)
        defer { _peak = 0; os_unfair_lock_unlock(lock) }
        return _peak
    }

    init(capacityFrames: Int, targetFrames: Int) {
        capacity = capacityFrames
        left = .allocate(capacity: capacityFrames)
        right = .allocate(capacity: capacityFrames)
        left.initialize(repeating: 0, count: capacityFrames)
        right.initialize(repeating: 0, count: capacityFrames)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        self.targetFrames = targetFrames
        self.headroomFrames = targetFrames * 2
    }

    deinit {
        left.deallocate()
        right.deallocate()
        lock.deallocate()
    }

    /// headroom：在目标之上还能多存多少（网络卡完一下子涌来的数据先存着，不急着丢）
    /// window：多少帧量一次积压；speedup：追延迟时放快的比例
    func setTarget(frames: Int, headroom: Int, window: Int, speedup: Float) {
        os_unfair_lock_lock(lock)
        targetFrames = max(64, min(frames, capacity / 3))
        headroomFrames = max(headroom, targetFrames)
        windowFrames = max(1024, window)
        self.speedup = max(0, min(speedup, 0.1))
        resetCatchUp()
        os_unfair_lock_unlock(lock)
    }

    func reset() {
        os_unfair_lock_lock(lock)
        readIdx = 0
        count = 0
        buffering = true
        resetCatchUp()
        os_unfair_lock_unlock(lock)
    }

    /// 持锁时调用
    private func resetCatchUp() {
        windowCount = 0
        windowMin = Int.max
        skipBudget = 0
    }

    /// 持锁时调用：实际按多少帧当目标
    private var effectiveTarget: Int { min(max(targetFrames, floorFrames), capacity / 2) }

    /// 写入 16 位交错立体声
    func write(interleaved src: UnsafePointer<Int16>, frames: Int) {
        os_unfair_lock_lock(lock)
        for i in 0..<frames {
            if count == capacity {
                readIdx = (readIdx + 1) % capacity
                count -= 1
            }
            let w = (readIdx + count) % capacity
            let l = Float(src[2 * i]) / 32768.0
            let r = Float(src[2 * i + 1]) / 32768.0
            left[w] = l
            right[w] = r
            let a = max(abs(l), abs(r))
            if a > _peak { _peak = a }
            count += 1
        }
        // 不论是否在攒缓冲，都不让积压超过上限（播放卡住时也不会攒出几秒延迟）
        let target = effectiveTarget
        if count > min(capacity - 1, target + headroomFrames) {
            let drop = count - target
            readIdx = (readIdx + drop) % capacity
            count -= drop
            _drops += 1
            resetCatchUp()
        }
        os_unfair_lock_unlock(lock)
    }

    /// 渲染线程调用
    func read(left outL: UnsafeMutablePointer<Float>, right outR: UnsafeMutablePointer<Float>, frames: Int) {
        os_unfair_lock_lock(lock)
        _renderCalls &+= 1
        floorFrames = frames + frames / 2
        let target = effectiveTarget
        if buffering {
            if count >= target {
                buffering = false
                resetCatchUp()
            } else {
                os_unfair_lock_unlock(lock)
                outL.update(repeating: 0, count: frames)
                outR.update(repeating: 0, count: frames)
                return
            }
        }

        // 一段时间里缓冲最少的时候都比目标多，多出来的就是白等的延迟，记下来慢慢追
        if count < windowMin { windowMin = count }
        windowCount += frames
        if windowCount >= windowFrames {
            let excess = windowMin - target
            skipBudget = excess > windowFrames / 50 ? excess : 0
            windowCount = 0
            windowMin = Int.max
        }

        let n = min(frames, count)
        var extra = 0
        if skipBudget > 0 && n == frames {
            extra = min(skipBudget, max(1, Int(Float(frames) * speedup)), count - frames - 1)
            if extra < 0 { extra = 0 }
        }
        if extra > 0 {
            // 多读 extra 帧、压成 frames 帧放出去：稍微快一点点，比直接丢一截听起来顺
            let step = Float(frames + extra) / Float(frames)
            for i in 0..<frames {
                let pos = Float(i) * step
                let k = Int(pos)
                let f = pos - Float(k)
                let a = (readIdx + k) % capacity
                let b = (a + 1) % capacity
                outL[i] = left[a] + (left[b] - left[a]) * f
                outR[i] = right[a] + (right[b] - right[a]) * f
            }
            readIdx = (readIdx + frames + extra) % capacity
            count -= frames + extra
            skipBudget -= extra
        } else {
            var copied = 0
            while copied < n {
                let chunk = min(n - copied, capacity - readIdx)
                (outL + copied).update(from: left + readIdx, count: chunk)
                (outR + copied).update(from: right + readIdx, count: chunk)
                readIdx = (readIdx + chunk) % capacity
                copied += chunk
            }
            count -= n
        }
        if n < frames {
            buffering = true
            _underruns += 1
        }
        os_unfair_lock_unlock(lock)
        if n < frames {
            (outL + n).update(repeating: 0, count: frames - n)
            (outR + n).update(repeating: 0, count: frames - n)
        }
    }

    struct Stats { let frames: Int; let underruns: Int; let drops: Int; let renderCalls: Int }

    var stats: Stats {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return Stats(frames: count, underruns: _underruns, drops: _drops, renderCalls: _renderCalls)
    }
}
