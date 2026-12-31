import Foundation

// Compile alongside App/Sharing/SharedManifest.swift and App/Sharing/AlbumTalkRules.swift. Runs without a simulator, a network or an account.
@main
enum CheckAlbumTalk {
    static var failures = 0
    static func check(_ what: String, _ ok: Bool) { if !ok { failures += 1; print("FAIL \(what)") } }
    static func said(_ id: Int64, _ entry: Int64, _ user: Int64, _ text: String, _ at: Double) -> TalkComment {
        TalkComment(id: id, entry: entry, user: user, name: "U\(user)", text: text, at: Date(timeIntervalSince1970: at))
    }

    static func main() {
        // a like is a thumb and nothing else
        for t in ["👍", "👍🏽", " 👍\n", "👍\u{FE0F}"] { check("like \(t.debugDescription)", TalkComment.isLike(t)) }
        for t in ["", "👍👍", "👍 nice", "👎", "like", "❤️"] { check("no like \(t.debugDescription)", !TalkComment.isLike(t)) }

        // text of other people
        check("a mention shows the name", TalkComment.clean("Hi @[Anna M](12), look") == "Hi @Anna M, look")
        check("direction and control characters go", TalkComment.clean("a\u{202E}b\u{0007}c") == "abc")
        check("families stay whole", TalkComment.clean("👨‍👩‍👧") == "👨‍👩‍👧")
        check("line breaks are bounded", TalkComment.clean("a\r\n\n\n\n\nb\n") == "a\n\nb")
        check("long text is cut", TalkComment.clean(String(repeating: "x", count: 100_000)).count == TalkComment.maxText)

        // what Drime answers: a list or an object, answers inside, numbers as text, odd ones left out
        let one = #"{"id":5,"file_id":"9","user_id":7,"content":"Hello","created_at":"2026-12-31T00:10:00.000000Z","first_name":"Anna","last_name":"M","archived":0,"replies":[{"id":6,"file_id":9,"user_id":8,"content":"Yes","user_email":"b@example.com"}]}"#
        let l = DrimeComments.read(Data("[\(one),{\"id\":\"x\"},{\"id\":4,\"content\":\"👍\",\"archived\":0},{\"id\":3,\"content\":\"old\",\"archived\":1}]".utf8)) ?? []
        check("comments and answers, oldest first", l.map(\.id) == [4, 5, 6])
        check("name, time and file", l[1].name == "Anna M" && l[1].at != nil && l[1].entry == 9 && l[2].name == "b@example.com" && l[0].name == "Someone")
        check("an object of comments", DrimeComments.read(Data("{\"0\":\(one)}".utf8))?.count == 2)
        check("nothing", DrimeComments.read(Data("[]".utf8)) == [] && DrimeComments.read(Data("<html>".utf8)) == nil)

        // what is asked for again
        let acts: [(id: Int64, entry: Int64)] = [(50, 3), (40, 2), (30, 3), (20, 1), (10, 99)]
        check("the new and the newest, only of this album", TalkRules.wanted(rows: [1, 2, 3], said: acts, seen: [:]) == [3, 2, 1])
        check("read before: only the newest again", TalkRules.wanted(rows: [1, 2, 3], said: acts, seen: [3: 50, 2: 40, 1: 20], again: 1) == [3])
        check("a new comment on an old photo", TalkRules.wanted(rows: [1, 2, 3], said: acts, seen: [3: 50, 2: 40, 1: 19], again: 1) == [3, 1])
        check("no more than allowed", TalkRules.wanted(rows: [1, 2, 3], said: acts, seen: [:], most: 2) == [3, 2])
        check("Drime doesn't say: the newest photos", TalkRules.wanted(rows: Array(1...100), said: nil, seen: [:]).count == 40)

        // likes and updates
        let day = 1_798_700_000.0
        let all = [said(1, 10, 7, "👍", day), said(2, 10, 7, "👍", day + 1), said(3, 11, 7, "👍🏻", day + 2), said(4, 10, 8, "👍", day + 3), said(5, 10, 8, "Nice", day + 4)]
        check("everybody likes once", TalkRules.likes(all.filter { $0.entry == 10 }).count == 2)
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        let u = TalkRules.updates(all, calendar: utc)
        check("updates, newest first", u.map(\.id) == ["c5", "l4", "l3"])
        check("likes of a day are one line, each photo once", u.last?.entries == [11, 10])

        // what is hidden
        var a = GuardList(), b = GuardList()
        a.set(.person, 7, hidden: true, name: "Anna", at: 100)
        b.set(.person, 7, hidden: false, at: 200); b.set(.album, 7, hidden: false, at: 50)
        check("the later counts, whatever the order", GuardList.merge([a, b]) == GuardList.merge([b, a]) && GuardList.merge([a, b]).ids(.person, hidden: true).isEmpty)
        var c = GuardList.merge([a, b]); c.set(.person, 7, hidden: true, at: 10)
        check("what is done last counts with a slow clock too", GuardList.merge([a, b, c]).ids(.person, hidden: true) == [7])
        check("person and album with one number are two things", c.ids(.album, hidden: true).isEmpty && c.ids(.album, hidden: false) == [7])
        check("written and read", (try? JSONDecoder().decode(GuardList.self, from: JSONEncoder().encode(c))) == c)
        let odd = Data(#"{"version":2,"more":1,"entries":[{"kind":"group","id":1,"hidden":true,"at":1},{"id":2},{"kind":"photo","id":3,"hidden":true,"at":1,"x":0}]}"#.utf8)
        check("odd entries don't take the others along", (try? JSONDecoder().decode(GuardList.self, from: odd))?.ids(.photo, hidden: true) == [3])
        check("own file", GuardList.isOne("shared-hidden-ab (1).json", of: "ab") && !GuardList.isOne("shared-hidden-ab.json", of: "cd") && !GuardList.isOne("shared-hidden-ab.json", of: ""))

        print(failures == 0 ? "Album talk: all checks passed" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
