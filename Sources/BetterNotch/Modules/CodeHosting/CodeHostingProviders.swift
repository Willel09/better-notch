import Foundation

/// Network clients for each provider. Everything here runs off the main actor.
/// Every credentialed request goes through `request`, which only accepts validated https URLs
/// built by `CHURL.endpoint`, uses an ephemeral session and never follows redirects.
enum CHAPI {
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain = ISO8601DateFormatter()
    private static let dateLock = NSLock()

    static func date(_ s: Any?) -> Date? {
        guard var s = s as? String else { return nil }
        dateLock.lock()
        defer { dateLock.unlock() }
        if let d = iso.date(from: s) ?? isoPlain.date(from: s) { return d }
        // Jira: 2024-05-01T10:20:30.000+0200 (no colon in the offset)
        if s.count > 5, let r = s.range(of: #"[+-]\d{4}$"#, options: .regularExpression) {
            let off = String(s[r]); s.replaceSubrange(r, with: off.prefix(3) + ":" + off.suffix(2))
            return iso.date(from: s) ?? isoPlain.date(from: s)
        }
        return nil
    }

    /// Ephemeral session: no cookies, cache or credential store, and redirects are refused so
    /// Authorization / PRIVATE-TOKEN headers can never follow a 3xx somewhere else.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.urlCredentialStorage = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForResource = 30
        return URLSession(configuration: c, delegate: CHNoRedirect(), delegateQueue: nil)
    }()

    static func request(_ url: URL, method: String = "GET", headers: [String: String], body: Any? = nil) async throws -> (Any?, Int) {
        try Task.checkCancellation()
        guard url.scheme?.lowercased() == "https", let h = url.host, CHURL.isValidHost(h), url.user == nil, url.password == nil else {
            throw CHError(message: "Refused to send credentials to a non-https or malformed URL.")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 20
        req.httpShouldHandleCookies = false
        req.setValue("BetterNotch", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = data.isEmpty ? nil : try? JSONSerialization.jsonObject(with: data)
        return (json, code)
    }

    static func basic(_ user: String, _ secret: String) -> String {
        "Basic " + Data("\(user):\(secret)".utf8).base64EncodedString()
    }

    static func check(_ code: Int, _ who: String) throws {
        switch code {
        case 200..<300: return
        case 300..<400: throw CHError(message: "\(who) answered with a redirect; it was not followed so your token isn't sent elsewhere. Check the URL.")
        case 401: throw CHError(message: "\(who) rejected the credentials (401).")
        case 403: throw CHError(message: "\(who) denied access (403). Check the token scopes.")
        case 404: throw CHError(message: "\(who): not found (404). Check the URL or repository names.")
        case 429: throw CHError(message: "\(who) rate limited this request. Try again later.")
        default: throw CHError(message: "\(who) error (\(code)).")
        }
    }

    // MARK: GitHub (GraphQL)

    static func github(token: String, cfg: CHConfig) async throws -> [PRItem] {
        guard let api = CHURL.githubAPI, let gql = CHURL.endpoint(api, "/graphql") else { throw CHError(message: "GitHub URL error.") }
        let query = """
        query($q: String!) { search(query: $q, type: ISSUE, first: 30) { nodes { ... on PullRequest {
          id number title url createdAt isDraft reviewDecision additions deletions changedFiles author { login avatarUrl(size: 48) } repository { nameWithOwner }
          commits(last: 1) { totalCount nodes { commit { statusCheckRollup { state } } } } } } } }
        """
        var queries = [("is:open is:pr review-requested:@me archived:false", false)]
        if cfg.includeMine { queries.append(("is:open is:pr author:@me archived:false", true)) }
        var out: [PRItem] = []
        var seen = Set<String>()
        for (q, mine) in queries {
            let (json, code) = try await request(gql, method: "POST",
                                                 headers: ["Authorization": "bearer \(token)"], body: ["query": query, "variables": ["q": q]])
            try check(code, "GitHub")
            guard let o = json as? [String: Any] else { throw CHError(message: "GitHub sent an unexpected reply.") }
            guard let search = (o["data"] as? [String: Any])?["search"] as? [String: Any],
                  let nodes = search["nodes"] as? [Any] else {
                throw CHError(message: "GitHub couldn't run the search. Check token permissions and try again.")
            }
            for case let n as [String: Any] in nodes {
                guard let id = n["id"] as? String, !seen.contains(id), let u = CHURL.link(n["url"]) else { continue }
                seen.insert(id)
                let repo = (n["repository"] as? [String: Any])?["nameWithOwner"] as? String ?? ""
                guard cfg.passesFilter(repo) else { continue }
                let ci = ((((n["commits"] as? [String: Any])?["nodes"] as? [[String: Any]])?.first?["commit"] as? [String: Any])?["statusCheckRollup"] as? [String: Any])?["state"] as? String ?? ""
                var item = PRItem(id: "gh-\(id)", provider: .github, repo: repo, ref: "#\(n["number"] as? Int ?? 0)",
                                  title: n["title"] as? String ?? "", author: (n["author"] as? [String: Any])?["login"] as? String ?? "ghost",
                                  created: date(n["createdAt"]) ?? Date(), url: u, ci: ci, review: n["reviewDecision"] as? String ?? "",
                                  draft: n["isDraft"] as? Bool ?? false, mine: mine)
                item.avatarURL = CHURL.link((n["author"] as? [String: Any])?["avatarUrl"])
                item.commits = (n["commits"] as? [String: Any])?["totalCount"] as? Int
                item.additions = n["additions"] as? Int
                item.deletions = n["deletions"] as? Int
                item.changedFiles = n["changedFiles"] as? Int
                out.append(item)
            }
        }
        return out
    }

    // MARK: GitLab (REST v4)

    static func gitlab(token: String, cfg: CHConfig) async throws -> [PRItem] {
        guard let base = cfg.gitlabBase else { throw CHError(message: "GitLab: the instance URL must be a valid https address.") }
        let headers = ["PRIVATE-TOKEN": token]
        guard let userURL = CHURL.endpoint(base, "/api/v4/user") else { throw CHError(message: "Invalid GitLab URL.") }
        let (u, uc) = try await request(userURL, headers: headers)
        try check(uc, "GitLab")
        guard let me = u as? [String: Any], let myID = me["id"] as? Int else { throw CHError(message: "GitLab: couldn't read your user.") }

        var lists: [([URLQueryItem], Bool)] = [([URLQueryItem(name: "reviewer_id", value: String(myID)), URLQueryItem(name: "scope", value: "all")], false)]
        if cfg.includeMine { lists.append(([URLQueryItem(name: "scope", value: "created_by_me")], true)) }
        var out: [PRItem] = []
        var numbers: [String: (project: Int, iid: Int)] = [:]
        var seen = Set<Int>()
        for (q, mine) in lists {
            let query = [URLQueryItem(name: "state", value: "opened"), URLQueryItem(name: "per_page", value: "30")] + q
            guard let url = CHURL.endpoint(base, "/api/v4/merge_requests", query) else { continue }
            let (json, code) = try await request(url, headers: headers)
            try check(code, "GitLab")
            guard let requests = json as? [[String: Any]] else { throw CHError(message: "GitLab sent an unexpected reply.") }
            for mr in requests {
                guard let gid = mr["id"] as? Int, !seen.contains(gid), let iid = mr["iid"] as? Int, let web = CHURL.link(mr["web_url"]) else { continue }
                seen.insert(gid)
                let full = (mr["references"] as? [String: Any])?["full"] as? String ?? ""
                let repo = full.components(separatedBy: "!").first ?? ""
                guard cfg.passesFilter(repo) else { continue }
                let review: String = switch mr["detailed_merge_status"] as? String ?? "" {
                case "not_approved": "REVIEW_REQUIRED"
                case "requested_changes": "CHANGES_REQUESTED"
                case "mergeable": "MERGEABLE"
                default: ""
                }
                var item = PRItem(id: "gl-\(gid)", provider: .gitlab, repo: repo, ref: "!\(iid)",
                                  title: mr["title"] as? String ?? "", author: (mr["author"] as? [String: Any])?["username"] as? String ?? "",
                                  created: date(mr["created_at"]) ?? Date(), url: web, review: review,
                                  draft: (mr["draft"] as? Bool) ?? (mr["work_in_progress"] as? Bool) ?? false, mine: mine)
                item.avatarURL = CHURL.link((mr["author"] as? [String: Any])?["avatar_url"])
                if let pid = mr["project_id"] as? Int { numbers[item.id] = (pid, iid) }
                out.append(item)
            }
        }
        // Pipeline state needs one call per merge request; bounded, numeric ids only.
        for i in out.indices.prefix(15) {
            try Task.checkCancellation()
            guard let n = numbers[out[i].id],
                  let url = CHURL.endpoint(base, "/api/v4/projects/\(n.project)/merge_requests/\(n.iid)") else { continue }
            if let res = try? await request(url, headers: headers), res.1 == 200,
               let st = ((res.0 as? [String: Any])?["head_pipeline"] as? [String: Any])?["status"] as? String {
                out[i].ci = switch st {
                case "success": "SUCCESS"
                case "failed": "FAILURE"
                case "canceled", "skipped": ""
                default: "PENDING"
                }
            }
        }
        return out
    }

    // MARK: Bitbucket Cloud (REST 2.0)

    private static func repoPath(_ repo: String) -> String? {
        let parts = repo.split(separator: "/").map(String.init)
        guard CHURL.isRepo(repo), parts.count == 2, let ws = CHURL.segment(parts[0]), let name = CHURL.segment(parts[1]) else { return nil }
        return "/2.0/repositories/\(ws)/\(name)"
    }

    static func bitbucket(secret: String, cfg: CHConfig) async throws -> [PRItem] {
        guard !cfg.bitbucketUser.isEmpty, !cfg.bitbucketUser.contains(":") else {
            throw CHError(message: "Bitbucket: add your username or Atlassian email in Settings.")
        }
        guard let api = CHURL.bitbucketAPI, let userURL = CHURL.endpoint(api, "/2.0/user") else { throw CHError(message: "Bitbucket URL error.") }
        guard cfg.includeMine || !cfg.bitbucketRepos.isEmpty else {
            throw CHError(message: "Bitbucket: add repositories to watch in Settings.")
        }
        guard cfg.bitbucketRepos.allSatisfy(CHURL.isRepo) else {
            throw CHError(message: "Bitbucket: enter watched repositories as workspace/repo.")
        }
        let headers = ["Authorization": basic(cfg.bitbucketUser, secret)]
        let (u, uc) = try await request(userURL, headers: headers)
        try check(uc, "Bitbucket")
        guard let me = u as? [String: Any], let uuid = me["uuid"] as? String, CHURL.matches(uuid, #"^\{[0-9A-Fa-f-]{36}\}$"#) else {
            throw CHError(message: "Bitbucket: couldn't read your user.")
        }

        var out: [PRItem] = []
        var hashes: [String: String] = [:]
        var seen = Set<String>()
        func add(_ values: [[String: Any]], mine: Bool) {
            for pr in values {
                let repo = ((pr["destination"] as? [String: Any])?["repository"] as? [String: Any])?["full_name"] as? String ?? ""
                let num = pr["id"] as? Int ?? 0
                let key = "\(repo)#\(num)"
                guard CHURL.isRepo(repo), !seen.contains(key), cfg.passesFilter(repo),
                      let href = CHURL.link(((pr["links"] as? [String: Any])?["html"] as? [String: Any])?["href"]) else { continue }
                seen.insert(key)
                let participants = pr["participants"] as? [[String: Any]] ?? []
                let states = participants.compactMap { $0["state"] as? String }
                let review = states.contains("changes_requested") ? "CHANGES_REQUESTED"
                    : participants.contains { $0["approved"] as? Bool == true } ? "APPROVED" : "REVIEW_REQUIRED"
                let item = PRItem(id: "bb-\(key)", provider: .bitbucket, repo: repo, ref: "#\(num)", title: pr["title"] as? String ?? "",
                                  author: (pr["author"] as? [String: Any])?["display_name"] as? String ?? "",
                                  created: date(pr["created_on"]) ?? Date(), url: href, review: review,
                                  draft: pr["draft"] as? Bool ?? false, mine: mine)
                if let h = ((pr["source"] as? [String: Any])?["commit"] as? [String: Any])?["hash"] as? String, CHURL.isCommit(h) {
                    hashes[item.id] = h
                }
                out.append(item)
            }
        }

        for repo in Set(cfg.bitbucketRepos).sorted() {
            guard let path = repoPath(repo),
                  let url = CHURL.endpoint(api, path + "/pullrequests", [
                      URLQueryItem(name: "q", value: "state=\"OPEN\" AND reviewers.uuid=\"\(uuid)\""),
                      URLQueryItem(name: "pagelen", value: "30"),
                      URLQueryItem(name: "fields", value: "+values.participants")]) else {
                continue
            }
            let (json, code) = try await request(url, headers: headers)
            try check(code, "Bitbucket (\(repo))")
            guard let values = (json as? [String: Any])?["values"] as? [[String: Any]] else {
                throw CHError(message: "Bitbucket sent an unexpected reply.")
            }
            add(values, mine: false)
        }
        if cfg.includeMine, let enc = CHURL.segment(uuid),
           let url = CHURL.endpoint(api, "/2.0/pullrequests/\(enc)", [URLQueryItem(name: "state", value: "OPEN"), URLQueryItem(name: "pagelen", value: "30")]) {
            let (json, code) = try await request(url, headers: headers)
            try check(code, "Bitbucket")
            guard let values = (json as? [String: Any])?["values"] as? [[String: Any]] else {
                throw CHError(message: "Bitbucket sent an unexpected reply.")
            }
            add(values, mine: true)
        }
        // Build status of the head commit, bounded.
        for i in out.indices.prefix(15) {
            try Task.checkCancellation()
            guard let hash = hashes[out[i].id], let path = repoPath(out[i].repo),
                  let url = CHURL.endpoint(api, path + "/commit/\(hash)/statuses", [URLQueryItem(name: "pagelen", value: "20")]) else { continue }
            if let res = try? await request(url, headers: headers), res.1 == 200 {
                let states = ((res.0 as? [String: Any])?["values"] as? [[String: Any]] ?? []).compactMap { $0["state"] as? String }
                if states.contains("FAILED") { out[i].ci = "FAILURE" }
                else if states.contains("INPROGRESS") { out[i].ci = "PENDING" }
                else if !states.isEmpty && states.allSatisfy({ $0 == "SUCCESSFUL" }) { out[i].ci = "SUCCESS" }
            }
        }
        return out
    }

    // MARK: Jira Cloud (REST v3)

    private static func jiraBase(_ cfg: CHConfig) throws -> URL {
        guard let base = cfg.jiraBase else { throw CHError(message: "Jira: the site must be a valid https address, e.g. your-team.atlassian.net.") }
        guard !cfg.jiraEmail.isEmpty, !cfg.jiraEmail.contains(":") else { throw CHError(message: "Jira: add your email in Settings.") }
        return base
    }

    private static func jiraKey(_ key: String) throws -> String {
        guard CHURL.isJiraKey(key), let k = CHURL.segment(key) else { throw CHError(message: "Jira: invalid issue key.") }
        return k
    }

    static func jira(token: String, cfg: CHConfig) async throws -> [PRItem] {
        let base = try jiraBase(cfg)
        let headers = ["Authorization": basic(cfg.jiraEmail, token)]
        let body: [String: Any] = ["jql": cfg.jiraJQL, "maxResults": 30,
                                   "fields": ["summary", "status", "priority", "issuetype", "assignee", "reporter", "created", "updated"]]
        guard let url = CHURL.endpoint(base, "/rest/api/3/search/jql") else { throw CHError(message: "Invalid Jira site.") }
        let (json, code) = try await request(url, method: "POST", headers: headers, body: body)
        if code == 400 { throw CHError(message: "Jira rejected the search. Check the JQL in Settings.") }
        try check(code, "Jira")
        guard let issues = (json as? [String: Any])?["issues"] as? [[String: Any]] else {
            throw CHError(message: "Jira sent an unexpected search reply.")
        }
        return issues.compactMap { i in
            guard let key = i["key"] as? String, let seg = try? jiraKey(key), let f = i["fields"] as? [String: Any],
                  let link = CHURL.endpoint(base, "/browse/\(seg)") else { return nil }
            let status = f["status"] as? [String: Any]
            var item = PRItem(id: "jira-\(key)", provider: .jira, repo: key.components(separatedBy: "-").first ?? "", ref: key,
                              title: f["summary"] as? String ?? "",
                              author: (f["assignee"] as? [String: Any])?["displayName"] as? String ?? "Unassigned",
                              created: date(f["updated"]) ?? date(f["created"]) ?? Date(), url: link, mine: false)
            item.issueKey = key
            item.status = status?["name"] as? String ?? ""
            item.statusCategory = (status?["statusCategory"] as? [String: Any])?["key"] as? String ?? ""
            item.issueType = (f["issuetype"] as? [String: Any])?["name"] as? String ?? ""
            item.priority = (f["priority"] as? [String: Any])?["name"] as? String ?? ""
            return item
        }
    }

    static func jiraTransitions(key: String, token: String, cfg: CHConfig) async throws -> [JiraTransition] {
        let base = try jiraBase(cfg)
        let k = try jiraKey(key)
        guard let url = CHURL.endpoint(base, "/rest/api/3/issue/\(k)/transitions") else { throw CHError(message: "Invalid Jira site.") }
        let (json, code) = try await request(url, headers: ["Authorization": basic(cfg.jiraEmail, token)])
        try check(code, "Jira")
        guard let transitions = (json as? [String: Any])?["transitions"] as? [[String: Any]] else {
            throw CHError(message: "Jira sent an unexpected transitions reply.")
        }
        return transitions.compactMap {
            guard let id = $0["id"] as? String, CHURL.matches(id, #"^[0-9]{1,12}$"#), let name = $0["name"] as? String else { return nil }
            return JiraTransition(id: id, name: name, to: ($0["to"] as? [String: Any])?["name"] as? String ?? name)
        }
    }

    static func jiraTransition(key: String, transitionID: String, token: String, cfg: CHConfig) async throws {
        let base = try jiraBase(cfg)
        let k = try jiraKey(key)
        guard CHURL.matches(transitionID, #"^[0-9]{1,12}$"#),
              let url = CHURL.endpoint(base, "/rest/api/3/issue/\(k)/transitions") else { throw CHError(message: "Jira: invalid transition.") }
        let (_, code) = try await request(url, method: "POST", headers: ["Authorization": basic(cfg.jiraEmail, token)],
                                          body: ["transition": ["id": transitionID]])
        try check(code, "Jira")
    }

    static func jiraDetail(key: String, token: String, cfg: CHConfig) async throws -> JiraDetail {
        let base = try jiraBase(cfg)
        let k = try jiraKey(key)
        guard let url = CHURL.endpoint(base, "/rest/api/3/issue/\(k)",
                                       [URLQueryItem(name: "fields", value: "summary,description,status,assignee,reporter,priority,issuetype,updated")]),
              let link = CHURL.endpoint(base, "/browse/\(k)") else { throw CHError(message: "Invalid Jira site.") }
        let (json, code) = try await request(url, headers: ["Authorization": basic(cfg.jiraEmail, token)])
        try check(code, "Jira")
        guard let f = (json as? [String: Any])?["fields"] as? [String: Any] else {
            throw CHError(message: "Jira sent an unexpected issue reply.")
        }
        return JiraDetail(key: key, summary: f["summary"] as? String ?? "",
                          description: adfText(f["description"]).trimmingCharacters(in: .whitespacesAndNewlines),
                          status: (f["status"] as? [String: Any])?["name"] as? String ?? "",
                          assignee: (f["assignee"] as? [String: Any])?["displayName"] as? String ?? "Unassigned",
                          reporter: (f["reporter"] as? [String: Any])?["displayName"] as? String ?? "",
                          priority: (f["priority"] as? [String: Any])?["name"] as? String ?? "",
                          issueType: (f["issuetype"] as? [String: Any])?["name"] as? String ?? "",
                          updated: date(f["updated"]), url: link)
    }

    /// Plain text from Atlassian Document Format.
    static func adfText(_ node: Any?, depth: Int = 0) -> String {
        guard depth < 64, let n = node as? [String: Any] else { return depth < 64 ? ((node as? String) ?? "") : "" }
        let type = n["type"] as? String ?? ""
        if type == "text" { return n["text"] as? String ?? "" }
        if type == "hardBreak" { return "\n" }
        if type == "mention" { return ((n["attrs"] as? [String: Any])?["text"] as? String) ?? "" }
        let inner = (n["content"] as? [Any] ?? []).map { adfText($0, depth: depth + 1) }.joined()
        switch type {
        case "paragraph", "heading", "codeBlock", "blockquote": return inner + "\n"
        case "listItem": return "• " + inner
        default: return inner
        }
    }
}

/// Refuses every HTTP redirect so credentials are never re-sent to another URL.
final class CHNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
