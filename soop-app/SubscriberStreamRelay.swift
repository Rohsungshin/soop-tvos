import Foundation

// MARK: - 구독 전용 방송 중계 (v1)
//
// 구독자 CDN은 master·variant·세그먼트 요청마다 90초짜리 서명 쿠키를 요구한다. tvOS의 AVPlayer는 쿠키를 item을 만들 때의
// 값으로 굳혀 쓰고 이후 갱신을 보지 않아, CDN을 직접 재생하면 약 100초 뒤 401로 멈춘다(docs/20261227-subscriber-broadcast-v1.md §1-4).
// 그래서 AVPlayer는 루프백 서버에 요청하고, 여기서 최신 서명으로 CDN에 대신 요청해 응답을 그대로 돌려준다.
// 플레이리스트의 URI에 호스트가 없어(상대경로·절대경로) 본문은 고치지 않는다.

final class SubscriberStreamRelay: @unchecked Sendable {

    /// 서명 하나가 열어 주는 범위(= 서명한 URL의 디렉터리)와 그 상태. 상태는 queue에서만 만진다.
    private final class Scope {
        let type: String
        let streamURL: URL
        let prefix: String
        /// 지금 쓰는 서명을 요청한 시각(성공했을 때만 갱신).
        var signedAt = Date.distantPast
        var isSigning = false
        /// 쓸 수 있는 서명이 없어 갱신을 기다리는 요청.
        var waiting: [() -> Void] = []

        init(type: String, streamURL: URL) {
            self.type = type
            self.streamURL = streamURL
            prefix = streamURL.deletingLastPathComponent().path + "/"
        }
    }

    private let bjId: String
    private let broadNo: String
    private let live: Scope
    private let scopes: [Scope]
    private let server = LocalHLSServer()
    private let queue = DispatchQueue(label: "soop.subscriber.relay")
    /// 서명을 다시 받는 나이. 유효 시간(90초)의 절반이라, 갱신이 실패해도 만료 전에 여러 번 다시 시도한다.
    private static let resignAge: TimeInterval = 45
    /// 이 나이까지는 갱신을 기다리지 않고 지금 서명으로 바로 보낸다.
    private static let usableAge: TimeInterval = 80

    /// - parameter originalURL: 구독자 타임머신(원본 화질). 없으면 view_url만 중계한다.
    init(bjId: String, broadNo: String, streamURL: URL, originalURL: URL?) {
        self.bjId = bjId
        self.broadNo = broadNo
        live = Scope(type: "subs_live", streamURL: streamURL)
        scopes = [live] + (originalURL.map { [Scope(type: "sub_timeshift", streamURL: $0)] } ?? [])
    }

    /// 루프백 서버를 열고 view_url의 첫 서명을 받는다(타임머신 서명은 첫 요청 때 받는다).
    /// completion(false) = 서명 거부(구독 아님·로그인 만료) 또는 네트워크 오류.
    func start(completion: @escaping (Bool) -> Void) {
        server.relay = { [weak self] path, respond in
            guard let self = self else { respond(503, nil, Data()); return }
            self.queue.async { self.handle(path: path, respond: respond) }
        }
        server.onReady = { [weak self] in
            guard let self = self else { return }
            self.queue.async { self.sign(self.live, completion) }
        }
        server.start()
    }

    func stop() { server.stop() }

    /// CDN URL → 중계 URL. AVPlayer에 넘기기 직전에만 바꾼다. 어느 CDN인지는 경로가 정하므로 호스트는 버려도 된다.
    func localURL(for url: URL) -> URL {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: true)
        c?.scheme = "http"
        c?.host = "127.0.0.1"
        c?.port = Int(server.port)
        return c?.url ?? url
    }

    private func sign(_ scope: Scope, _ completion: ((Bool) -> Void)? = nil) {
        scope.isSigning = true
        let requestedAt = Date()
        SOOPAPIClient.shared.signSubscriberStream(type: scope.type, bjId: bjId, broadNo: broadNo,
                                                  streamURL: scope.streamURL) { [weak self] ok in
            guard let self = self else { return }
            self.queue.async {
                scope.isSigning = false
                if ok { scope.signedAt = requestedAt }
                completion?(ok)
                let pending = scope.waiting
                scope.waiting = []
                pending.forEach { $0() }   // 실패했어도 보낸다 — 응답이 없으면 AVPlayer가 매달린다
            }
        }
    }

    private func handle(path: String, respond: @escaping LocalHLSServer.RelayResponse) {
        // url.path는 퍼센트 디코딩된 값이라 %2e%2e도 걸린다. 쿼리(토큰)는 검사하지 않는다.
        guard let scope = scopes.first(where: { path.hasPrefix($0.prefix) }),
              let url = URL(string: path, relativeTo: scope.streamURL)?.absoluteURL,
              url.path.hasPrefix(scope.prefix), !url.path.contains("..") else {
            respond(404, nil, Data())
            return
        }
        let age = Date().timeIntervalSince(scope.signedAt)
        if age > Self.resignAge, !scope.isSigning { sign(scope) }
        if age < Self.usableAge {
            fetch(url, respond: respond)
        } else {
            scope.waiting.append { [weak self] in self?.fetch(url, respond: respond) }
        }
    }

    /// 서명 쿠키는 HTTPCookieStorage.shared에서 경로에 맞는 것이 자동으로 실린다.
    private func fetch(_ url: URL, respond: @escaping LocalHLSServer.RelayResponse) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.setValue("https://play.sooplive.com/", forHTTPHeaderField: "Referer")
        req.setValue("https://play.sooplive.com", forHTTPHeaderField: "Origin")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            let http = resp as? HTTPURLResponse
            // 본문을 받다가 끊겨도 resp는 200이다. 그대로 넘기면 AVPlayer가 빈 세그먼트를 정상으로 받아들인다.
            let status = err == nil ? (http?.statusCode ?? 502) : 502
            if status != 200 { print("[Relay] upstream http \(status) \(url.lastPathComponent)") }
            respond(status, http?.value(forHTTPHeaderField: "Content-Type"), data ?? Data())
        }.resume()
    }
}
