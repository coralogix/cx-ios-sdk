//
//  SDKSampler.swift
//
//
//  Created by Coralogix Dev Team on 14/08/2024.
//

import Foundation

protocol SamplerProtocol {
    func shouldInitialized() -> Bool
}

struct SDKSampler: SamplerProtocol {
    /// Value between `0.0` and `100.0`,
    ///  where `0.0` means SDK will not initialized and `100.0` means ALL events will be sent.
    let sampleRate: Int

    init(sampleRate: Int) {
        self.sampleRate = max(0, min(100, sampleRate))
    }

    /// Based on the sampling rate,
    /// it returns random value deciding if the SDK should be "initialized" or not.
    /// - Returns: `true` if SDK should be initialized and `false` if it should be dropped.
    func shouldInitialized() -> Bool {
        return Int.random(in: 0..<100) < sampleRate
    }
}
