//
//  Logger.swift
//

import Foundation

protocol CXLogger {
    func log(level: LogLevel,
             message: @autoclosure () -> String,
             metadata: [String: Any]?,
             file: String,
             function: String,
             line: Int)
}

extension CXLogger {
    func log(level: LogLevel,
             _ message: @autoclosure () -> String,
             metadata: [String: Any]? = nil,
             file: String = #fileID,
             function: String = #function,
             line: Int = #line) {
        log(level: level,
            message: message(),
            metadata: metadata,
            file: file,
            function: function,
            line: line)
    }
}

struct NoopLogger: CXLogger {
    init() {}
    func log(level: LogLevel,
                    message: @autoclosure () -> String,
                    metadata: [String: Any]?,
                    file: String,
                    function: String,
                    line: Int) {}
}
