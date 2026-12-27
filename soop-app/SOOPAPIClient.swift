import Foundation
import Security

// MARK: - SOOP 네이티브 API 클라이언트
//
// WKWebView 없이 SOOP의 HTTP API를 직접 호출한다.
// 1. 홈 페이지 HTML 스크래핑으로 라이브 방송 목록 추출
// 2. player_live_api.php 로 방송 메타데이터/스트림 URL 획득
// 3. broad_stream_assign.html 로 인증된 m3u8 URL 획득 (fallback)

struct LiveBroadcast {
    let bjId: String
    let broadNo: String
    let title: String
    let bjNick: String
    let thumbnailURL: URL?
    let viewerCount: Int
    let category: String
}

/// SOOP 카테고리 — sch.sooplive.com categoryList API 응답을 모델화
struct SOOPCategory {
    let code: String        // "00040019"
    let name: String        // "리그 오브 레전드"
    let viewCount: Int      // 시청자 합계
    let imageURL: URL?      // 카테고리 대표 이미지
    let tags: [String]      // 고정 태그
}

/// 즐겨찾기 BJ — myapi.sooplive.co.kr/api/favorite 응답
struct FavoriteBJ {
    let bjId: String
    let nick: String
    let isLive: Bool
    let stationName: String
    /// **현재 시청자 수** (`broad_info[0].total_view_cnt`). 오프라인이면 0.
    ///
    /// 응답 최상위의 `total_view_cnt`는 이름과 달리 채널 **누적** 방문자 수다
    /// (실측 2026-09-10: 어떤 BJ는 누적 45,813,776 / 현재 1,411). 그걸 카드에 쓰면
    /// "4581.4만 시청"처럼 표시된다. `broad_info`의 값은 `pc_view_cnt + mobile_view_cnt`와
    /// 같고 `chapi …/station`의 `current_sum_viewer`와도 12명 전원 일치했다.
    let liveViewerCount: Int
    let lastBroadStart: String?
    /// 라이브일 때 응답의 `broad_info`가 실어 주는 방송 썸네일(480x270).
    /// 없으면 프로필 이미지로 대체한다.
    let thumbnailURL: URL?
}

struct StreamInfo {
    let bjId: String
    let broadNo: String
    let title: String
    let bjNick: String
    let viewURL: URL          // 실제 AVPlayer로 넘길 m3u8 URL
    let timeShiftURL: URL?    // TS 필드 (인증 토큰 포함된 fallback)
    let aid: String?
    let resolution: String
    let isLive: Bool
    /// SOOP 등급(19 = 성인). 네이티브 경로 게이트용(docs/20261010 §2-3). 기본 0(일반).
    let grade: Int
    /// 비밀번호 방송 여부. 네이티브 경로 게이트용.
    let isPasswordRoom: Bool
    /// 구독 전용 방송(P_MIN_TIER > 0)의 view_url. 구독자 CDN은 이 URL로 받은 서명 쿠키가 있어야 열린다
    /// (`signSubscriberStream`). 일반 방송은 nil.
    var subscriberStreamURL: URL? = nil
    /// 구독 전용 방송의 구독자 타임머신(TS_TYPE=2) media playlist. 원본 화질(`resolution`)이며 별도 서명이 필요하다. 없으면 nil.
    var originalURL: URL? = nil
}

enum SOOPAPIError: Error {
    case invalidURL
    case invalidResponse
    case decodingFailed(String)
    case streamUnavailable(String)
    case notLive
    /// SOOP `RESULT=-6`/`-8` — 세션을 갱신해 재시도했는데도 막혔다. 계정에 성인 시청 권한이 없는 경우로 본다.
    case adultVerificationRequired
    /// SOOP `RESULT=-6`/`-8`에서 세션을 갱신하려 했으나 자격증명이 거부됐거나 없다(만료인지 계정 권한인지 가릴 수 없다).
    case loginRequired
    /// 비밀번호 방송(BPWD=Y)인데 비밀번호가 아직 입력되지 않음. UI에서 비번을 받아 재시도해야 함.
    case passwordRequired
    /// 비밀번호를 입력했으나 서버가 AID를 발급하지 않음(비번 불일치).
    case passwordIncorrect
    /// SOOP `RESULT=-14` — 구독 전용 방송인데 로그인한 계정의 구독 등급이 모자란다. minTier 1 = 모든 구독, 2 = 구독 플러스.
    case subscriptionRequired(minTier: Int)
}

extension Notification.Name {
    static let soopLoginSucceeded = Notification.Name("soopLoginSucceeded")
}

final class SOOPAPIClient {

    static let shared = SOOPAPIClient()

    private let session: URLSession
    private let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    private init() {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.timeoutIntervalForRequest = 15
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = [
            "User-Agent": userAgent,
            "Accept-Language": "ko-KR,ko;q=0.9,en-US;q=0.8,en;q=0.7"
        ]
        self.session = URLSession(configuration: config)

        // .env에 SOOP_COOKIES=name1=val1; name2=val2 형식으로 저장된 쿠키를 부팅 시 주입.
        // 네이버 OAuth 등 복잡한 로그인 흐름을 우회하기 위한 수동 세션 주입.
        Self.injectCookiesFromEnv()
        // 로그인 서버(soop-login-svr)로 받은 세션이 있으면 .env 값보다 우선한다.
        if let saved = Self.loadServerSession() {
            Self.injectCookieString(saved, source: "server session (keychain)")
        }
    }

    /// .env에서 SOOP_COOKIES 값을 읽어 HTTPCookieStorage.shared 에 주입.
    /// 포맷: `SOOP_COOKIES=_au=xxx; _au3rd=yyy; AuthTicket=zzz; UserTicket=www`
    static func injectCookiesFromEnv() {
        guard let path = Bundle.main.path(forResource: ".env", ofType: nil),
              let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            print("[SOOPAPI] .env not found — no manual cookies")
            return
        }
        var cookieString = ""
        content.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("SOOP_COOKIES=") {
                cookieString = String(trimmed.dropFirst("SOOP_COOKIES=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            }
        }
        guard !cookieString.isEmpty else {
            print("[SOOPAPI] SOOP_COOKIES not in .env")
            return
        }
        injectCookieString(cookieString, source: ".env")
    }

    /// `name1=val1; name2=val2` 형식의 쿠키 문자열을 HTTPCookieStorage.shared 에 주입. 주입한 쿠키 수를 반환.
    /// (.env 의 SOOP_COOKIES / 로그인 서버가 보낸 쿠키 공용)
    @discardableResult
    static func injectCookieString(_ cookieString: String, source: String) -> Int {
        var injected = 0
        for pair in cookieString.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            let name = parts[0], value = parts[1]
            // 오래된 AbroadChk/AbroadVod=FAIL 은 주입하지 않는다. (19+ 차단의 원인은 아니다 — clearStaleAbroadFail 참고)
            if (name == "AbroadChk" || name == "AbroadVod"), value.uppercased().contains("FAIL") {
                print("[SOOPAPI] skip injecting stale block flag \(name)=\(value)")
                continue
            }
            // 로그인·즐겨찾기 API는 sooplive.co.kr, 스트리밍/검색은 sooplive.com 이라
            // 두 도메인 모두에 심어야 한다. (.co.kr 이 빠지면 myapi 호출에 쿠키가 실리지 않음)
            // host-only 형태는 넣지 않는다 — 옛 값이 미러링으로 새 세션을 덮었다(docs/20260924-adult-and-password-rooms-v1.md).
            for domain in [".sooplive.com", ".sooplive.co.kr"] {
                let props: [HTTPCookiePropertyKey: Any] = [
                    .name: name,
                    .value: value,
                    .domain: domain,
                    .path: "/",
                    .expires: Date(timeIntervalSinceNow: 60 * 60 * 24 * 30)
                ]
                if let cookie = HTTPCookie(properties: props) {
                    HTTPCookieStorage.shared.setCookie(cookie)
                    injected += 1
                }
            }
        }
        print("[SOOPAPI] injected \(injected) cookies from \(source)")
        return injected
    }

    /// 로그인 세션 쿠키를 스트리밍 도메인(.sooplive.com)에 복제.
    ///
    /// 로그인은 login.sooplive.co.kr(.co.kr), 스트림 API는 live.sooplive.com(.com)으로
    /// 등록 도메인이 달라 쿠키가 교차 전송되지 않는다. 그래서 로그인/연령확인된 세션이
    /// player_live_api.php 에 전혀 도달하지 못해 RESULT=-6 이 나온다.
    /// .sooplive.co.kr 에 저장된 쿠키를 .sooplive.com 으로 그대로 복제해 세션을 잇는다.
    ///
    /// 소스는 `.sooplive.co.kr` 정확히 일치만 — host-only 사본(옛 빌드가 디스크에 남긴 것)까지 잡으면 옛 값이 이길 수 있다.
    static func mirrorAuthCookiesToStreamingDomain() {
        let store = HTTPCookieStorage.shared
        guard let all = store.cookies else { return }
        var mirrored = 0
        for c in all where c.domain == ".sooplive.co.kr" {
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: c.name,
                .value: c.value,
                .domain: ".sooplive.com",
                .path: "/",
            ]
            if let exp = c.expiresDate { props[.expires] = exp }
            if c.isSecure { props[.secure] = "TRUE" }
            if let cookie = HTTPCookie(properties: props) {
                store.setCookie(cookie)
                mirrored += 1
            }
        }
        print("[SOOPAPI] mirrored \(mirrored) auth cookies .co.kr → .sooplive.com")
    }

    /// 로그인 응답·play 페이지 등이 심는 AbroadChk/AbroadVod=FAIL 쿠키 제거.
    /// 19+ 차단의 원인은 아니다(유효한 AuthTicket과 함께 보내면 RESULT=1, 2026-09-26 실측). 제거는 무해해 유지한다.
    static func clearStaleAbroadFail() {
        let store = HTTPCookieStorage.shared
        for c in store.cookies ?? [] where (c.name == "AbroadChk" || c.name == "AbroadVod") {
            if c.value.uppercased().contains("FAIL") {
                store.deleteCookie(c)
                print("[SOOPAPI] cleared stale \(c.name)=\(c.value) on \(c.domain)")
            }
        }
    }

    // MARK: - 네이티브 로그인 (login.sooplive.co.kr/app/LoginAction.php)
    //
    // yt-dlp #11266 패턴 그대로. .env의 SOOP_ID / SOOP_PASSWORD 로 POST 로그인.
    // 성공 시 AuthTicket·UserTicket·BbsTicket 등이 HTTPCookieStorage.shared 에 저장됨.

    private var hasLoggedInOnce = false
    /// 서버가 .env의 ID/PW를 거부했거나 ID/PW가 없다. .env는 실행 중 바뀌지 않으므로 이 실행 동안 다시 POST하지 않는다.
    private var credentialsUnusable = false
    private let loginLock = NSLock()

    private var credentialsUnusableLocked: Bool {
        loginLock.lock(); defer { loginLock.unlock() }
        return credentialsUnusable
    }

    private func markCredentialsUnusable() {
        loginLock.lock(); credentialsUnusable = true; loginLock.unlock()
    }

    /// .env에서 ID/PW 읽어 로그인 시도. 결과는 콜백.
    /// - completion: success=true이면 로그인 성공, 쿠키가 세션에 저장됨.
    func login(completion: @escaping (Bool, String?) -> Void) {
        if credentialsUnusableLocked && !hasServerSession {
            completion(false, "credentials rejected earlier in this run")
            return
        }
        performLogin { ok, err in
            self.loginLock.lock()
            // 알림은 첫 성공 때만 — 재로그인마다 보내면 HOME/MY가 목록을 다시 불러 포커스가 튄다.
            let isFirstSuccess = ok && !self.hasLoggedInOnce
            if ok { self.hasLoggedInOnce = true }
            self.loginLock.unlock()
            if isFirstSuccess {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .soopLoginSucceeded, object: nil)
                }
            }
            completion(ok, err)
        }
    }

    private func performLogin(completion: @escaping (Bool, String?) -> Void) {
        // 로그인 서버로 받은 세션이 있으면 .env ID/PW 로 POST 하지 않고 그 세션을 다시 심는다.
        // (.env 계정이 서버로 로그인한 계정을 덮어쓰지 않도록)
        if let saved = Self.loadServerSession() {
            Self.injectCookieString(saved, source: "server session (keychain)")
            completion(true, nil)
            return
        }
        guard let creds = Self.loadCredentialsFromEnv(),
              !creds.id.isEmpty, !creds.pw.isEmpty else {
            print("[SOOPAPI] login: no credentials in .env")
            markCredentialsUnusable()
            completion(false, "No SOOP_ID / SOOP_PASSWORD in .env")
            return
        }
        guard let url = URL(string: "https://login.sooplive.co.kr/app/LoginAction.php") else {
            completion(false, "invalid URL")
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("https://login.sooplive.co.kr", forHTTPHeaderField: "Origin")
        req.setValue("https://login.sooplive.co.kr/afreeca/login.php", forHTTPHeaderField: "Referer")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "szWork", value: "login"),
            URLQueryItem(name: "szType", value: "json"),
            URLQueryItem(name: "szUid", value: creds.id),
            URLQueryItem(name: "szPassword", value: creds.pw),
            URLQueryItem(name: "isSaveId", value: "false"),
            URLQueryItem(name: "szScriptVar", value: "oLoginRet"),
            URLQueryItem(name: "szAction", value: "")
        ]
        req.httpBody = form.percentEncodedQuery?.data(using: .utf8)

        session.dataTask(with: req) { data, response, error in
            if let error = error {
                completion(false, error.localizedDescription)
                return
            }
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(false, "decoding failed")
                return
            }
            let result = (json["RESULT"] as? Int) ?? Int((json["RESULT"] as? String) ?? "0") ?? 0
            if result == 1 {
                // 쿠키 자동 저장 (URLSession이 HTTPCookieStorage.shared 사용 중)
                let cookies = HTTPCookieStorage.shared.cookies?.filter { $0.domain.contains("sooplive") } ?? []
                print("[SOOPAPI] login OK — \(cookies.count) cookies stored")
                // 로그인 세션을 스트리밍 도메인(.sooplive.com)으로 복제
                Self.mirrorAuthCookiesToStreamingDomain()
                completion(true, nil)
            } else {
                let msg = "RESULT=\(result) (\(json))"
                print("[SOOPAPI] login FAILED: \(msg)")
                // 서버가 자격증명을 거부했다. (네트워크/디코딩 오류는 일시적일 수 있어 기록하지 않는다)
                self.markCredentialsUnusable()
                completion(false, msg)
            }
        }.resume()
    }

    private struct Creds { let id: String; let pw: String }

    private static func loadCredentialsFromEnv() -> Creds? {
        guard let path = Bundle.main.path(forResource: ".env", ofType: nil),
              let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            return nil
        }
        var id = "", pw = ""
        content.enumerateLines { line, _ in
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("SOOP_ID=") { id = String(t.dropFirst("SOOP_ID=".count)).trimmingCharacters(in: .whitespaces) }
            if t.hasPrefix("SOOP_PASSWORD=") { pw = String(t.dropFirst("SOOP_PASSWORD=".count)).trimmingCharacters(in: .whitespaces) }
        }
        return Creds(id: id, pw: pw)
    }

    // MARK: - 서버 로그인 (soop-login-svr) 쿠키 적용
    //
    // 로그인 서버가 PC 브라우저 로그인으로 캡처한 쿠키("AuthTicket=..; UserTicket=..; ...")를 주입하고
    // get_private_info 로 로그인 여부를 검증한다. 통과하면 Keychain 에 저장해 다음 실행에도 쓴다.

    private static let keychainService = "com.ssroh.soop-app"
    private static let serverSessionAccount = "soop.server.cookies"

    /// 로그인 서버로 받은 세션이 저장돼 있는지.
    var hasServerSession: Bool { Self.loadServerSession() != nil }

    /// 서버 쿠키를 주입·검증한다. completion(성공 여부, 닉네임).
    /// 검증 실패 시 주입 전 쿠키 상태로 되돌린다 — 실패한 시도가 기존 세션을 망가뜨리지 않도록.
    func applyServerCookies(_ cookieString: String, completion: @escaping (Bool, String?) -> Void) {
        let store = HTTPCookieStorage.shared
        let snapshot = store.cookies?.filter { $0.domain.contains("sooplive") } ?? []
        guard Self.injectCookieString(cookieString, source: "login server") > 0 else {
            completion(false, nil)
            return
        }
        verifyLogin { loggedIn, nickname in
            guard loggedIn else {
                print("[SOOPAPI] applyServerCookies: 검증 실패 — 쿠키 롤백")
                for c in store.cookies ?? [] where c.domain.contains("sooplive") { store.deleteCookie(c) }
                snapshot.forEach { store.setCookie($0) }
                completion(false, nil)
                return
            }
            Self.saveServerSession(cookieString)
            self.loginLock.lock(); self.hasLoggedInOnce = true; self.loginLock.unlock()
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .soopLoginSucceeded, object: nil)
            }
            completion(true, nickname)
        }
    }

    /// `afevent2.sooplive.co.kr/api/get_private_info.php` — CHANNEL.IS_LOGIN == 1 이면 로그인 상태(비로그인 -1).
    private func verifyLogin(completion: @escaping (_ loggedIn: Bool, _ nickname: String?) -> Void) {
        guard let url = URL(string: "https://afevent2.sooplive.co.kr/api/get_private_info.php") else {
            completion(false, nil)
            return
        }
        var req = URLRequest(url: url)
        req.setValue("https://www.sooplive.co.kr/", forHTTPHeaderField: "Referer")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        session.dataTask(with: req) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: Self.sanitizeJSONBytes(data)) as? [String: Any],
                  let channel = json["CHANNEL"] as? [String: Any] else {
                completion(false, nil)
                return
            }
            let isLogin = (channel["IS_LOGIN"] as? Int) ?? Int(channel["IS_LOGIN"] as? String ?? "") ?? -1
            let nick = channel["LOGIN_NICK"] as? String
            completion(isLogin == 1, (nick?.isEmpty == false) ? nick : nil)
        }.resume()
    }

    private static func keychainQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: keychainService,
         kSecAttrAccount as String: serverSessionAccount]
    }

    private static func saveServerSession(_ cookieString: String) {
        let query = keychainQuery()
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = Data(cookieString.utf8)
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attrs as CFDictionary, nil)
        if status != errSecSuccess { print("[SOOPAPI] server session keychain save failed: \(status)") }
    }

    private static func loadServerSession() -> String? {
        var query = keychainQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    // MARK: - 이미지 URL 규칙

    /// BJ 프로필 이미지 URL.
    ///
    /// `stimg.sooplive.com/LOGO/<앞2자>/<bjId>/<bjId>.webp` 가 원본이고,
    /// 경로 중간에 `/m/`을 끼우면 **100px 폭 소형 썸네일**이 나온다.
    /// Apple TV 4K는 @2x로 그리므로(400pt 카드 = 800px) 100px 이미지는 크게 뭉개진다.
    /// 실측(2026-09-10): `/m/` 변형 100x133 vs 원본 420x559 — 폭 기준 3~4배 차이.
    /// webp가 jpg보다 크거나 같아(어떤 BJ는 2배) webp를 쓴다.
    static func profileImageURL(bjId: String) -> URL? {
        guard !bjId.isEmpty else { return nil }
        let prefix = String(bjId.prefix(2))
        return URL(string: "https://stimg.sooplive.com/LOGO/\(prefix)/\(bjId)/\(bjId).webp")
    }

    // MARK: - 즐겨찾기 BJ 목록 (myapi.sooplive.co.kr/api/favorite)

    /// 로그인된 사용자의 즐겨찾기 BJ 목록 가져오기. 로그인 안 됐으면 빈 결과.
    func fetchFavorites(completion: @escaping (Result<[FavoriteBJ], SOOPAPIError>) -> Void) {
        guard let url = URL(string: "https://myapi.sooplive.co.kr/api/favorite") else {
            completion(.failure(.invalidURL))
            return
        }
        var req = URLRequest(url: url)
        req.setValue("https://www.sooplive.co.kr/", forHTTPHeaderField: "Referer")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        session.dataTask(with: req) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = json["data"] as? [[String: Any]] else {
                completion(.failure(.invalidResponse))
                return
            }
            var favs: [FavoriteBJ] = []
            var seenBJIDs = Set<String>()
            for f in list {
                guard let bjId = f["user_id"] as? String, !bjId.isEmpty else { continue }
                // 같은 BJ가 응답에 중복으로 들어오면 첫 항목만 사용
                guard seenBJIDs.insert(bjId).inserted else { continue }
                let nick = (f["user_nick"] as? String) ?? bjId
                let isLive = (f["is_live"] as? Bool) ?? false
                let station = (f["station_name"] as? String) ?? ""
                let lastStart = f["last_broad_start"] as? String
                // 라이브면 broad_info[0]에 현재 방송 정보가 들어 있다.
                //  · broad_img: 방송 썸네일. 프로토콜 상대 URL("//liveimg...")이라 https를 붙인다.
                //    쿼리의 캐시버스터는 1분 단위 시간 버킷이라 같은 분 안에서는 URL이 안정적이다.
                //  · total_view_cnt: 현재 시청자 수. (최상위의 동명 필드는 누적값이라 쓰면 안 된다)
                var thumb: URL?
                var viewers = 0
                if let broad = (f["broad_info"] as? [[String: Any]])?.first {
                    if let img = broad["broad_img"] as? String, !img.isEmpty {
                        thumb = URL(string: img.hasPrefix("//") ? "https:" + img : img)
                    }
                    viewers = (broad["total_view_cnt"] as? Int) ?? 0
                }
                favs.append(FavoriteBJ(
                    bjId: bjId, nick: nick, isLive: isLive,
                    stationName: station, liveViewerCount: viewers,
                    lastBroadStart: lastStart, thumbnailURL: thumb
                ))
            }
            // 정렬: 라이브 → 즐겨찾기 추가 순
            let sorted = favs.sorted { ($0.isLive ? 1 : 0) > ($1.isLive ? 1 : 0) }
            print("[SOOPAPI] fetchFavorites: \(sorted.count) (\(sorted.filter{$0.isLive}.count) live)")
            completion(.success(sorted))
        }.resume()
    }

    // MARK: - 실시간 카테고리 API (sch.sooplive.com)

    /// 모든 SOOP 카테고리를 페이지네이션으로 가져온다.
    /// `https://sch.sooplive.com/api.php?m=categoryList&szPlatform=pc&nPageNo=N&nListCnt=100`
    /// view_cnt 기준 정렬되어 있음.
    func fetchCategories(maxPages: Int = 7,
                        completion: @escaping (Result<[SOOPCategory], SOOPAPIError>) -> Void) {
        let group = DispatchGroup()
        // 페이지별 결과를 분리 보관 — 응답 도착 순서가 dedup 결과에 영향을 미치지 않게 한다.
        // (기존 버그: 7페이지를 병렬 호출하면 allCats에 append되는 순서가 비결정적이라
        // 같은 code로 다른 name이 들어올 때 새로고침마다 어느 쪽이 살아남는지 바뀌었음.
        // 예: 같은 code에 페이지 1=여행, 페이지 2=토크/캠방으로 응답하던 케이스에서
        // 페이지 2가 먼저 도착하면 토크/캠방이 우선 채택되어 라벨이 뒤바뀌었다.)
        var pageResults: [Int: [SOOPCategory]] = [:]
        let lock = NSLock()

        for page in 1...maxPages {
            group.enter()
            let urlStr = "https://sch.sooplive.com/api.php?m=categoryList&szPlatform=pc&nPageNo=\(page)&nListCnt=100"
            guard let url = URL(string: urlStr) else { group.leave(); continue }
            var req = URLRequest(url: url)
            req.setValue("https://www.sooplive.com/", forHTTPHeaderField: "Referer")
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            session.dataTask(with: req) { data, _, _ in
                defer { group.leave() }
                guard let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let dataDict = json["data"] as? [String: Any],
                      let list = dataDict["list"] as? [[String: Any]] else {
                    // 실패한 페이지는 pageResults에 들어가지 않는다 (아래 notify에서 판정)
                    return
                }
                var pageCats: [SOOPCategory] = []
                for c in list {
                    let code = (c["category_no"] as? String) ?? ""
                    let name = (c["category_name"] as? String) ?? ""
                    let vcnt = (c["view_cnt"] as? Int) ?? Int(c["view_cnt"] as? String ?? "0") ?? 0
                    let imgStr = (c["cate_img"] as? String) ?? ""
                    let tags = (c["fixed_tags"] as? [String]) ?? []
                    guard !code.isEmpty, !name.isEmpty else { continue }
                    pageCats.append(SOOPCategory(
                        code: code, name: name, viewCount: vcnt,
                        imageURL: URL(string: imgStr), tags: tags
                    ))
                }
                lock.lock(); pageResults[page] = pageCats; lock.unlock()
            }.resume()
        }
        group.notify(queue: .main) {
            // 결정적 머지: 페이지 번호 오름차순으로 순회하여 첫 등장 entry를 채택.
            // 같은 code의 다른 name이 더 뒷 페이지에 또 나오더라도 무시 → 결과가 항상 같음.
            var seen = Set<String>()
            var unique: [SOOPCategory] = []
            for page in 1...maxPages {
                for cat in pageResults[page] ?? [] {
                    if seen.insert(cat.code).inserted {
                        unique.append(cat)
                    }
                }
            }
            // 정렬: view_cnt 내림차순
            let sorted = unique.sorted { $0.viewCount > $1.viewCount }
            let missingPages = (1...maxPages).filter { pageResults[$0] == nil }
            print("[SOOPAPI] fetchCategories: \(sorted.count) categories (deterministic merge)"
                  + (missingPages.isEmpty ? "" : ", failed pages=\(missingPages)"))
            // 1페이지(view_cnt 상위 100개)가 빠진 부분 결과를 성공으로 넘기면
            // "인기 상위 3/12/15개"를 뽑는 HOME/탐색/검색이 전혀 다른 카테고리를 인기로 표시하고,
            // LIVE 헤더는 줄어든 개수를 단정적으로 보여준다. 부분 결과는 실패로 처리한다.
            // (2~7페이지 실패는 목록 뒷부분이 짧아질 뿐이라 그대로 성공)
            if sorted.isEmpty || pageResults[1] == nil {
                completion(.failure(.invalidResponse))
            } else {
                completion(.success(sorted))
            }
        }
    }

    /// 특정 카테고리의 라이브 방송 목록 가져오기.
    /// `https://sch.sooplive.com/api.php?m=categoryContentsList&szCateNo={CODE}&szType=live`
    func fetchBroadcasts(byCategory cateCode: String,
                        pageCount: Int = 60,
                        completion: @escaping (Result<[LiveBroadcast], SOOPAPIError>) -> Void) {
        let urlStr = "https://sch.sooplive.com/api.php?m=categoryContentsList&szType=live&nPageNo=1&nListCnt=\(pageCount)&szPlatform=pc&szCateNo=\(cateCode)&szOrder=view_cnt_desc&strmLangType="
        guard let url = URL(string: urlStr) else {
            completion(.failure(.invalidURL))
            return
        }
        var req = URLRequest(url: url)
        req.setValue("https://www.sooplive.com/", forHTTPHeaderField: "Referer")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        session.dataTask(with: req) { data, _, error in
            if let error = error {
                print("[SOOPAPI] fetchBroadcasts error: \(error)")
                completion(.failure(.invalidResponse))
                return
            }
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let dataDict = json["data"] as? [String: Any],
                  let list = dataDict["list"] as? [[String: Any]] else {
                completion(.failure(.invalidResponse))
                return
            }
            var results: [LiveBroadcast] = []
            for b in list {
                let bjId = (b["user_id"] as? String) ?? ""
                let nick = (b["user_nick"] as? String) ?? bjId
                let title = (b["broad_title"] as? String) ?? nick
                let thumb = (b["thumbnail"] as? String) ?? ""
                let bno = String((b["broad_no"] as? Int) ?? Int((b["broad_no"] as? String) ?? "0") ?? 0)
                let cate = (b["broad_cate_no"] as? String) ?? ""
                let viewCnt = (b["view_cnt"] as? Int) ?? Int((b["view_cnt"] as? String) ?? "0") ?? 0
                guard !bjId.isEmpty, bno != "0" else { continue }
                results.append(LiveBroadcast(
                    bjId: bjId, broadNo: bno,
                    title: title, bjNick: nick,
                    thumbnailURL: URL(string: thumb),
                    viewerCount: viewCnt,
                    category: cate
                ))
            }
            print("[SOOPAPI] fetchBroadcasts(\(cateCode)): \(results.count) live")
            completion(.success(results))
        }.resume()
    }

    // MARK: - 인기 BJID 폴링
    //
    // SOOP의 라이브 리스트 API가 client-side rendering이라 단순 HTTP 호출로
    // 얻기 어려움. 대신 잘 알려진 인기 BJ들의 BJID를 하드코딩해 player_live_api로
    // 각자 라이브 상태를 폴링한다. RESULT==1 && BSTATUS=="BROADING" 인 것만 표시.

    static let knownBJIDs: [String] = [
        // 게임 (GTA / 기타)
        "khm11903",      // 봉준 (GTA)
        "phonics1",      // 김민교 (GTA)
        "rrvv17",        // 항상#킴성태 (GTA)
        "iamquaddurup",  // 장지수 (GTA)
        "dlsn9911",      // 제갈금자 (GTA)
        "joey1114",      // 저라뎃 (GTA)
        "b13246",        // 타요* (GTA)
        "gksdidqksxn",   // 준밧드 (GTA)
        "brainzerg7",    // Calm_김윤환 (스타크래프트)
        // 토크/캠방
        "devil0108",     // 감스트
        "wnnw",          // 남순
        // 버튜버 (시도 — BJID 추측)
        "bichan_v",
        "yuumi_v",
        "lupinasol",
        // 스포츠 / 기타
        "kbo_official",
        "sports_kr",
        "soop_sports",
        // 음악
        "music_live",
        "mc1004"
    ]

    /// 주어진 BJID 리스트 전체를 폴링해서 라이브 중인 방송만 반환.
    /// 카테고리 페이지에서 스크래핑한 BJID 풀로 호출.
    func fetchLiveListForBJIDs(_ bjids: [String],
                              completion: @escaping (Result<[LiveBroadcast], SOOPAPIError>) -> Void) {
        // type=live를 보내므로 보내기 직전 미러링(늦은 응답이 .com 티켓을 지웠으면 19+ BJ가 빠진다).
        Self.mirrorAuthCookiesToStreamingDomain()
        let group = DispatchGroup()
        var results: [LiveBroadcast] = []
        let lock = NSLock()

        for bjId in bjids {
            group.enter()
            _fetchChannelMeta(bjId: bjId, broadNo: "0") { meta in
                defer { group.leave() }
                guard let meta = meta else { return }
                let thumb = URL(string: "https://liveimg.sooplive.com/m/\(meta.broadNo)?\(Int.random(in: 1...999))")
                let bc = LiveBroadcast(
                    bjId: meta.bjId, broadNo: meta.broadNo,
                    title: meta.title.isEmpty ? meta.bjNick : meta.title,
                    bjNick: meta.bjNick,
                    thumbnailURL: thumb,
                    viewerCount: 0,
                    category: meta.cate
                )
                lock.lock(); results.append(bc); lock.unlock()
            }
        }
        group.notify(queue: .main) {
            print("[SOOPAPI] fetchLiveListForBJIDs(\(bjids.count)): \(results.count) live")
            completion(.success(results))
        }
    }

    /// 라이브 방송 목록을 가져온다.
    /// - parameter categoryPrefix: 카테고리 CATE 코드 prefix (예: "00040000"=게임).
    ///   nil이면 카테고리 필터 없이 전체.
    func fetchLiveList(categoryPrefix: String? = nil,
                      completion: @escaping (Result<[LiveBroadcast], SOOPAPIError>) -> Void) {
        let group = DispatchGroup()
        var results: [LiveBroadcast] = []
        let lock = NSLock()

        for bjId in Self.knownBJIDs {
            group.enter()
            _fetchChannelMeta(bjId: bjId, broadNo: "0") { meta in
                defer { group.leave() }
                guard let meta = meta else { return }
                let thumb = URL(string: "https://liveimg.sooplive.com/m/\(meta.broadNo)?\(Int.random(in: 1...999))")
                let bc = LiveBroadcast(
                    bjId: meta.bjId, broadNo: meta.broadNo,
                    title: meta.title.isEmpty ? meta.bjNick : meta.title,
                    bjNick: meta.bjNick,
                    thumbnailURL: thumb,
                    viewerCount: 0,
                    category: meta.cate
                )
                lock.lock(); results.append(bc); lock.unlock()
                print("[SOOPAPI] live: \(meta.bjId) cate=\(meta.cate) title=\(meta.title.prefix(30))")
            }
        }
        group.notify(queue: .main) {
            print("[SOOPAPI] fetchLiveList: total live=\(results.count), filter=\(categoryPrefix ?? "ALL")")
            for r in results {
                print("  → \(r.bjId) cate=\(r.category) title=\(r.title.prefix(40))")
            }
            // 카테고리 필터 — STRICT (매칭 없으면 빈 결과 반환)
            var filtered = results
            if let prefix = categoryPrefix, !prefix.isEmpty {
                let cat4 = String(prefix.prefix(4))
                filtered = results.filter { $0.category.hasPrefix(cat4) }
                print("  filter prefix=\(cat4) → matched \(filtered.count)")
            }
            print("  → returning \(filtered.count) broadcasts")
            completion(.success(filtered))
        }
    }

    /// 가벼운 채널 메타 조회 — 카테고리 필터링용. 스트림 URL은 받지 않음 (빠름).
    private struct ChannelMeta {
        let bjId: String
        let broadNo: String
        let title: String
        let bjNick: String
        let cate: String
    }

    private func _fetchChannelMeta(bjId: String, broadNo: String, completion: @escaping (ChannelMeta?) -> Void) {
        guard let url = URL(string: "https://live.sooplive.com/afreeca/player_live_api.php?bjid=\(bjId)") else {
            completion(nil); return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("https://play.sooplive.com", forHTTPHeaderField: "Origin")
        req.setValue("https://play.sooplive.com/\(bjId)", forHTTPHeaderField: "Referer")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = "bid=\(bjId)&bno=0&type=live&pwd=&player_type=html5&stream_type=common&quality=master&mode=landing&from_api=0".data(using: .utf8)

        session.dataTask(with: req) { data, _, _ in
            guard let data = data else { completion(nil); return }
            let clean = Self.sanitizeJSONBytes(data)
            guard let j = try? JSONSerialization.jsonObject(with: clean) as? [String: Any],
                  let c = j["CHANNEL"] as? [String: Any],
                  let result = c["RESULT"] as? Int ?? Int((c["RESULT"] as? String) ?? "0"),
                  result == 1,
                  let bstatus = c["BSTATUS"] as? String,
                  bstatus == "BROADING",
                  let bno = c["BNO"] as? String else {
                completion(nil); return
            }
            completion(ChannelMeta(
                bjId: bjId, broadNo: bno,
                title: c["TITLE"] as? String ?? "",
                bjNick: c["BJNICK"] as? String ?? bjId,
                cate: c["CATE"] as? String ?? ""
            ))
        }.resume()
    }

    // MARK: - 스트림 정보 (player_live_api.php)

    /// 익명 시청용 쿠키 부트스트랩 — 홈 + 플레이 페이지 방문해서 _au, _ausa, _ausb 같은
    /// 세션 쿠키를 받아둔 뒤 API를 호출하면 스트림 URL의 인증이 통과될 가능성이 높아진다.
    private func bootstrapCookies(forBJID bjId: String, broadNo: String, completion: @escaping () -> Void) {
        let urls: [String] = [
            "https://www.sooplive.com/",
            "https://play.sooplive.com/\(bjId)/\(broadNo)"
        ]
        let group = DispatchGroup()
        for str in urls {
            guard let u = URL(string: str) else { continue }
            var req = URLRequest(url: u)
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9", forHTTPHeaderField: "Accept")
            group.enter()
            session.dataTask(with: req) { _, _, _ in group.leave() }.resume()
        }
        group.notify(queue: .global()) { completion() }
    }

    /// - parameter password: 비밀번호 방송(BPWD=Y) 입장용 비밀번호. nil이면 미입력 상태로 간주.
    func fetchStreamInfo(bjId: String, broadNo: String, password: String? = nil,
                        completion: @escaping (Result<StreamInfo, SOOPAPIError>) -> Void) {
        bootstrapCookies(forBJID: bjId, broadNo: broadNo) { [weak self] in
            // play 페이지 방문이 AbroadChk=FAIL 을 찍을 수 있으므로 호출 직전에 제거하고,
            // 로그인 세션이 .com 으로 확실히 복제돼 있도록 한 번 더 미러링한다.
            Self.clearStaleAbroadFail()
            Self.mirrorAuthCookiesToStreamingDomain()
            self?._fetchStreamInfo(bjId: bjId, broadNo: broadNo, password: password, completion: completion)
        }
    }

    /// - parameter reloginAttempted: -6/-8/-14로 세션을 갱신해 다시 보낸 호출이면 true(재시도 1회, 또 막히면 `.adultVerificationRequired`).
    private func _fetchStreamInfo(bjId: String, broadNo: String, password: String?,
                                 reloginAttempted: Bool = false,
                                 completion: @escaping (Result<StreamInfo, SOOPAPIError>) -> Void) {
        guard let url = URL(string: "https://live.sooplive.com/afreeca/player_live_api.php?bjid=\(bjId)") else {
            completion(.failure(.invalidURL))
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("https://play.sooplive.com", forHTTPHeaderField: "Origin")
        req.setValue("https://play.sooplive.com/\(bjId)/\(broadNo)", forHTTPHeaderField: "Referer")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        // 비번방(BPWD=Y)이면 입력 비번을 실어 보낸다. 정답이면 TS URL을 바로 받을 수도 있어 고화질에 유리.
        let body = "bid=\(bjId)&bno=\(broadNo)&type=live&pwd=\(Self.formEncode(password ?? ""))&player_type=html5&stream_type=common&quality=master&mode=landing&from_api=0&is_revive=false"
        req.httpBody = body.data(using: .utf8)

        session.dataTask(with: req) { data, response, error in
            if let error = error {
                completion(.failure(.invalidResponse))
                print("[SOOPAPI] fetchStreamInfo error: \(error)")
                return
            }
            guard let data = data else {
                completion(.failure(.invalidResponse))
                return
            }

            // SOOP 응답에 제어문자가 끼어있는 경우가 있어 sanitize 후 파싱
            let sanitized = Self.sanitizeJSONBytes(data)
            guard let json = try? JSONSerialization.jsonObject(with: sanitized) as? [String: Any],
                  let channel = json["CHANNEL"] as? [String: Any] else {
                completion(.failure(.decodingFailed("CHANNEL field missing")))
                return
            }

            let result = (channel["RESULT"] as? Int) ?? Int(channel["RESULT"] as? String ?? "0") ?? 0
            let bstatus = channel["BSTATUS"] as? String ?? ""
            // -6(19+)/-8(19+ 비번방)은 세션 없음·만료에서 나온다. 로그인해 한 번만 다시 보내고, 그래도 막히면 계정 문제로 본다.
            let adultGate = (result == -6 || result == -8)
            // -14(구독 전용)도 세션이 없거나 만료되면 구독 중인 계정에 똑같이 나온다. 한 번 갱신해 본 뒤 판단한다.
            let minTier = (channel["P_MIN_TIER"] as? Int) ?? Int(channel["P_MIN_TIER"] as? String ?? "0") ?? 0
            let subscriptionGate = (result == -14)
            if adultGate || subscriptionGate, !reloginAttempted {
                print("[SOOPAPI] _fetchStreamInfo: RESULT=\(result) → refresh session and retry once")
                self.login { ok, err in
                    // 로그인 실패면 재요청해도 같다. 거부면 설정 문제, 아니면(네트워크 등) 일시적이다.
                    guard ok else {
                        let rejected = self.credentialsUnusableLocked
                        print("[SOOPAPI] re-login failed (\(err ?? "-")) → \(rejected ? "loginRequired" : "transient")")
                        completion(.failure(rejected ? (subscriptionGate ? .subscriptionRequired(minTier: minTier) : .loginRequired)
                                                     : .streamUnavailable("로그인 서버에 연결하지 못했습니다. 다시 시도하세요")))
                        return
                    }
                    Self.mirrorAuthCookiesToStreamingDomain()   // 보내기 직전 미러링(늦은 응답이 .com 티켓을 지웠을 수 있다)
                    self._fetchStreamInfo(bjId: bjId, broadNo: broadNo, password: password,
                                          reloginAttempted: true, completion: completion)
                }
                return
            }
            if adultGate {
                print("[SOOPAPI] _fetchStreamInfo: RESULT=\(result) again after re-login → adultVerificationRequired")
                completion(.failure(.adultVerificationRequired))
                return
            }
            if subscriptionGate {
                print("[SOOPAPI] _fetchStreamInfo: RESULT=-14 P_MIN_TIER=\(minTier) → subscriptionRequired")
                completion(.failure(.subscriptionRequired(minTier: minTier)))
                return
            }
            if result != 1 || bstatus != "BROADING" {
                print("[SOOPAPI] _fetchStreamInfo: RESULT=\(result) BSTATUS=\(bstatus) → notLive")
                completion(.failure(.notLive))
                return
            }

            // 비밀번호 방송: BPWD=Y. 비번 미입력(1차 진입)이면 UI가 프롬프트를 띄우도록 신호만 보낸다.
            // 실제 비번 검증은 아래 fetchAID(type=aid)에서 이뤄지고, AID 미발급 시 passwordIncorrect로 매핑.
            let isPasswordRoom = (channel["BPWD"] as? String) == "Y"
            if isPasswordRoom, (password ?? "").isEmpty {
                print("[SOOPAPI] _fetchStreamInfo: BPWD=Y, no password → passwordRequired")
                completion(.failure(.passwordRequired))
                return
            }

            let bjNick = channel["BJNICK"] as? String ?? bjId
            let title = channel["TITLE"] as? String ?? ""
            let resolution = channel["RESOLUTION"] as? String ?? ""
            let grade = (channel["GRADE"] as? Int) ?? Int(channel["GRADE"] as? String ?? "0") ?? 0
            let initialAid = (channel["AID"] as? String) ?? (channel["hls_authentication_key"] as? String)
            // 구독 전용 방송은 구독자 CDN의 view_url로 재생한다. TS(타임머신)는 서명을 받아야 열리므로 primary로 쓰지 않고
            // 원본 화질 선택지(originalURL)로만 넘긴다.
            let isSubscriberOnly = minTier > 0
            let rawTS = channel["TS"] as? String ?? ""
            let tsURLString = isSubscriberOnly ? "" : rawTS
            let tsType = (channel["TS_TYPE"] as? Int) ?? Int(channel["TS_TYPE"] as? String ?? "0") ?? 0
            let originalURL = (isSubscriberOnly && tsType == 2) ? URL(string: rawTS) : nil
            let actualBNO = (channel["BNO"] as? String) ?? broadNo

            // 1080p 우회 시도: TS URL을 viewURL로 먼저 시도, view_url+aid는 fallback
            // Chrome video element는 TS URL로 1080p~1440p를 받음. AVPlayer는 native HLS이라
            // 미디어 스택 레벨에서 동일 처리될 가능성. 401 받으면 PlayerViewController가
            // timeShiftURL(여기선 view_url+aid)로 자동 fallback.
            Self.mirrorAuthCookiesToStreamingDomain()   // type=aid도 보내기 직전 미러링(같은 이유)
            self.fetchAID(bjId: bjId, broadNo: actualBNO, password: password) { aidResult in
                let aid = (try? aidResult.get()) ?? initialAid
                if let aid = aid, !aid.isEmpty {
                    self.fetchViewURL(broadNo: actualBNO, bjId: bjId,
                                      cdn: isSubscriberOnly ? Self.subscriberCDN : Self.publicCDN) { vResult in
                        switch vResult {
                        case .success(let vurl):
                            let composed = URL(string: vurl.absoluteString + "?aid=" + aid) ?? vurl
                            // viewURL = TS (고화질 시도), timeShiftURL = view_url+aid (540p fallback)
                            let primary: URL
                            let fallback: URL?
                            if let ts = URL(string: tsURLString), !tsURLString.isEmpty {
                                primary = ts
                                fallback = composed
                                print("[SOOPAPI] primary(TS, \(resolution)): \(tsURLString.prefix(140))")
                                print("[SOOPAPI] fallback(view_url+aid): \(composed.absoluteString.prefix(140))")
                            } else {
                                primary = composed
                                fallback = nil
                                print("[SOOPAPI] only view_url+aid available")
                            }
                            let info = StreamInfo(
                                bjId: bjId, broadNo: actualBNO,
                                title: title, bjNick: bjNick,
                                viewURL: primary,
                                timeShiftURL: fallback,
                                aid: aid, resolution: resolution, isLive: true,
                                grade: grade, isPasswordRoom: isPasswordRoom,
                                subscriberStreamURL: isSubscriberOnly ? vurl : nil,
                                originalURL: originalURL
                            )
                            completion(.success(info))
                        case .failure:
                            // view_url 실패 → TS 시도
                            if let ts = URL(string: tsURLString), !tsURLString.isEmpty {
                                let info = StreamInfo(
                                    bjId: bjId, broadNo: actualBNO,
                                    title: title, bjNick: bjNick,
                                    viewURL: ts, timeShiftURL: ts,
                                    aid: aid, resolution: resolution, isLive: true,
                                    grade: grade, isPasswordRoom: isPasswordRoom
                                )
                                completion(.success(info))
                            } else {
                                completion(.failure(.streamUnavailable("view_url+TS both failed")))
                            }
                        }
                    }
                } else if let ts = URL(string: tsURLString), !tsURLString.isEmpty {
                    let info = StreamInfo(
                        bjId: bjId, broadNo: actualBNO,
                        title: title, bjNick: bjNick,
                        viewURL: ts, timeShiftURL: ts,
                        aid: nil, resolution: resolution, isLive: true,
                        grade: grade, isPasswordRoom: isPasswordRoom
                    )
                    completion(.success(info))
                } else if isPasswordRoom, case .failure(.streamUnavailable(_)) = aidResult {
                    // 서버가 응답은 정상 반환했으나 AID를 발급하지 않음(RESULT=0) = 비밀번호 불일치.
                    // 네트워크/파싱 실패(.invalidResponse/.decodingFailed)는 아래 일반 오류로 떨군다 —
                    // 정답을 넣었는데 일시적 오류가 났을 때 "비번 틀림"으로 오표기하지 않기 위함.
                    print("[SOOPAPI] _fetchStreamInfo: BPWD=Y, AID denied (RESULT=0) → passwordIncorrect")
                    completion(.failure(.passwordIncorrect))
                } else {
                    completion(.failure(.streamUnavailable("no auth available")))
                }
            }
        }.resume()
    }

    /// AID 별도 호출 — `type=aid` 로 player_live_api.php에 다시 POST.
    /// 로그인 세션 쿠키가 있어야 RESULT=1 + AID 반환됨.
    /// - parameter password: 비밀번호 방송이면 입력 비번. 서버가 이 값으로 AID 발급 여부를 결정한다.
    private func fetchAID(bjId: String, broadNo: String, password: String? = nil,
                         completion: @escaping (Result<String, SOOPAPIError>) -> Void) {
        guard let url = URL(string: "https://live.sooplive.com/afreeca/player_live_api.php?bjid=\(bjId)") else {
            completion(.failure(.invalidURL))
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("https://play.sooplive.com", forHTTPHeaderField: "Origin")
        req.setValue("https://play.sooplive.com/\(bjId)/\(broadNo)", forHTTPHeaderField: "Referer")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let body = "bid=\(bjId)&bno=\(broadNo)&type=aid&pwd=\(Self.formEncode(password ?? ""))&player_type=html5&stream_type=common&quality=master&mode=landing&from_api=0"
        req.httpBody = body.data(using: .utf8)

        session.dataTask(with: req) { data, _, _ in
            guard let data = data else {
                completion(.failure(.invalidResponse))
                return
            }
            let clean = Self.sanitizeJSONBytes(data)
            guard let json = try? JSONSerialization.jsonObject(with: clean) as? [String: Any],
                  let channel = json["CHANNEL"] as? [String: Any] else {
                completion(.failure(.decodingFailed("AID response invalid")))
                return
            }
            // RESULT가 1이고 AID가 있어야 성공
            if let aid = channel["AID"] as? String, !aid.isEmpty {
                completion(.success(aid))
            } else {
                completion(.failure(.streamUnavailable("AID not granted (login required?)")))
            }
        }.resume()
    }

    // MARK: - view_url + AID (TS가 안 될 때 시도)

    static let publicCDN = "lg_cdn_pc_web"
    /// 구독 전용 방송용. 일반 CDN은 구독 전용 방송에 400(Invalid Sub Request)을 준다.
    static let subscriberCDN = "lg_cdn_pc_web_subscribe"

    func fetchViewURL(broadNo: String, bjId: String, cdn: String = publicCDN,
                     quality: String = "master",
                     completion: @escaping (Result<URL, SOOPAPIError>) -> Void) {
        let urlStr = "https://livestream-manager.sooplive.com/broad_stream_assign.html?return_type=\(cdn)&use_cors=true&cors_origin_url=play.sooplive.com&broad_key=\(broadNo)-common-\(quality)-hls&player_mode=embed&time=\(Int.random(in: 1...100000))"
        guard let url = URL(string: urlStr) else {
            completion(.failure(.invalidURL))
            return
        }
        var req = URLRequest(url: url)
        req.setValue("https://play.sooplive.com", forHTTPHeaderField: "Origin")
        req.setValue("https://play.sooplive.com/\(bjId)/\(broadNo)", forHTTPHeaderField: "Referer")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        session.dataTask(with: req) { data, _, error in
            if let error = error {
                completion(.failure(.invalidResponse))
                print("[SOOPAPI] fetchViewURL error: \(error)")
                return
            }
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let viewURL = json["view_url"] as? String,
                  let url = URL(string: viewURL) else {
                completion(.failure(.streamUnavailable("view_url missing")))
                return
            }
            completion(.success(url))
        }.resume()
    }

    // MARK: - 구독 전용 방송 서명 (private_auth.php)

    /// 구독 전용 방송의 CDN 서명 쿠키(CloudFront-*)를 받는다. SOOP 웹 플레이어와 같은 요청이며, 로그인 계정이
    /// 구독 중일 때만 발급된다. 쿠키는 응답의 Set-Cookie로 HTTPCookieStorage.shared에 저장된다.
    /// 유효 시간이 90초라 재생하는 동안 계속 다시 받아야 한다(SubscriberStreamRelay).
    /// - parameter type: `subs_live`(view_url) 또는 `sub_timeshift`(타임머신).
    func signSubscriberStream(type: String, bjId: String, broadNo: String, streamURL: URL, completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: "https://live.sooplive.com/api/private_auth.php") else {
            completion(false)
            return
        }
        Self.mirrorAuthCookiesToStreamingDomain()
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("https://play.sooplive.com", forHTTPHeaderField: "Origin")
        req.setValue("https://play.sooplive.com/\(bjId)/\(broadNo)", forHTTPHeaderField: "Referer")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = "type=\(type)&strm_id=\(bjId)&broad_no=\(broadNo)&url=\(Self.formEncode(streamURL.absoluteString))"
            .data(using: .utf8)

        session.dataTask(with: req) { data, _, error in
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: Self.sanitizeJSONBytes($0)) as? [String: Any] }
            let result = json?["result"] as? Int
            if result != 1 {
                let code = (json?["data"] as? [String: Any])?["code"] as? Int
                print("[SOOPAPI] signSubscriberStream(\(type)) failed: result=\(result ?? 0) code=\(code ?? 0) err=\((error as NSError?)?.code ?? 0)")
            }
            completion(result == 1)
        }.resume()
    }

    // MARK: - 유틸

    /// application/x-www-form-urlencoded 본문에 넣을 값을 안전하게 퍼센트 인코딩.
    /// 비밀번호에 `&`, `=`, 공백, 한글 등이 들어와도 본문이 깨지지 않도록 영숫자 외 전부 인코딩.
    private static func formEncode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
    }

    /// SOOP 응답에 종종 끼는 제어문자(0x00-0x1F 중 \n, \r, \t 제외)를 제거.
    private static func sanitizeJSONBytes(_ data: Data) -> Data {
        var out = Data()
        out.reserveCapacity(data.count)
        for byte in data {
            if byte >= 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 {
                out.append(byte)
            }
        }
        return out
    }

    private static func extractContext(html: String, around offset: Int, span: Int) -> String {
        let ns = html as NSString
        let start = max(0, offset - span)
        let end = min(ns.length, offset + span)
        return ns.substring(with: NSRange(location: start, length: end - start))
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let m = re.firstMatch(in: text, range: range), m.numberOfRanges > 1 else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    // MARK: - 자동 테스트 하니스 (--soop-selftest 실행 인자로만 동작)
    //
    // 시뮬레이터에서 `xcrun simctl launch --console-pty ... --soop-selftest` 로 실행하면
    // 환경변수 SOOP_TEST_BJID 의 방송에 대해 로그인 → 스트림 해석 → 1080p 변형 존재 여부까지
    // 검사하고 `SELFTEST_RESULT:` 한 줄로 결과를 출력한다. UI 조작 없이 인증/화질 로직만 검증.
    func runSelfTest() {
        let bjId = (ProcessInfo.processInfo.environment["SOOP_TEST_BJID"] ?? "").trimmingCharacters(in: .whitespaces)
        guard !bjId.isEmpty else {
            Self.writeSelfTestResult("FAIL reason=no_bjid set_SOOP_TEST_BJID_env")
            return
        }
        // 비번방 검증용. SOOP_TEST_PWD를 지정하지 않으면 nil이라 기존과 같다.
        let pwd = ProcessInfo.processInfo.environment["SOOP_TEST_PWD"]
        Self.writeSelfTestResult("RUNNING bjId=\(bjId)")
        login { ok, err in
            print("SELFTEST: login ok=\(ok) err=\(err ?? "-")")
            self.fetchStreamInfo(bjId: bjId, broadNo: "0", password: pwd) { result in
                let abroad = HTTPCookieStorage.shared.cookies?
                    .first(where: { $0.name == "AbroadChk" })?.value ?? "(none)"
                switch result {
                case .success(let info):
                    self.checkPlaylist1080(url: info.viewURL) { has1080, variants in
                        Self.writeSelfTestResult("PASS_STREAM has1080=\(has1080) resolution=\(info.resolution) abroadChk=\(abroad) login=\(ok)\nVARIANTS: \(variants)")
                    }
                case .failure(let e):
                    Self.writeSelfTestResult("FAIL_STREAM error=\(e) abroadChk=\(abroad) login=\(ok)")
                }
            }
        }
    }

    /// 자동 테스트 결과를 앱 Documents/selftest_result.txt 에 기록 (stdout 캡처가 불안정하므로 파일 사용).
    private static func writeSelfTestResult(_ line: String) {
        print("SELFTEST_RESULT: \(line)")
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("selftest_result.txt")
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }

    /// 주어진 m3u8(또는 TS 마스터) URL을 받아 1080p 변형 포함 여부를 검사.
    private func checkPlaylist1080(url: URL, completion: @escaping (Bool, String) -> Void) {
        var req = URLRequest(url: url)
        req.setValue("https://play.sooplive.com", forHTTPHeaderField: "Referer")
        req.setValue("https://play.sooplive.com", forHTTPHeaderField: "Origin")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        session.dataTask(with: req) { data, _, _ in
            guard let data = data, let s = String(data: data, encoding: .utf8) else {
                completion(false, "(no playlist body)")
                return
            }
            let has1080 = s.contains("x1080") || s.contains(",1080") || s.lowercased().contains("1080p")
            let resLines = s.split(separator: "\n")
                .filter { $0.uppercased().contains("RESOLUTION") }
                .joined(separator: " | ")
            completion(has1080, resLines.isEmpty ? "(no RESOLUTION tags — media playlist)" : resLines)
        }.resume()
    }
}
