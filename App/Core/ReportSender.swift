import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking      // scripts/check-report.swift on Linux
#endif

/// Sends a problem report to the website, which mails it to the developer. Only when the person presses Send (`ReportPage`).
enum ReportSender {
    static let address: URL = {
        #if DEBUG && targetEnvironment(simulator)
        // tests never write to the developer
        URL(string: ProcessInfo.processInfo.environment["HR_REPORT_TO"] ?? "http://127.0.0.1:9/report")!
        #else
        URL(string: "https://fotos.saurabhbansal.dev/report")!
        #endif
    }()

    enum Failure: Error, Equatable {
        /// No answer: no connection, or a broken one
        case offline
        /// Too many reports in a short time
        case busy
        /// The website can't pass it on at the moment
        case unavailable
    }

    static func send(_ report: ReportRequest, to address: URL = address, session: URLSession = .shared) async throws {
        var request = URLRequest(url: address, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let answer: URLResponse
        do { (_, answer) = try await session.upload(for: request, from: report.json()) }
        catch is CancellationError { throw CancellationError() }
        catch { throw Failure.offline }
        switch (answer as? HTTPURLResponse)?.statusCode {
        case 200: return
        case 429: throw Failure.busy
        default: throw Failure.unavailable
        }
    }
}
