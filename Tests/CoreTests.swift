import XCTest

final class CoreTests: XCTestCase {
    func testFetchWithLiterals() throws {
        var resp = Data("* 3 FETCH (UID 4900 RFC822.SIZE 900000 BODYSTRUCTURE ((\"IMAGE\" \"JPEG\" (\"NAME\" {9}\r\n".utf8)
        resp.append(Data("foto1.jpg".utf8))
        resp.append(Data(") NIL NIL \"BASE64\" 1 NIL (\"ATTACHMENT\" (\"FILENAME*\" \"utf-8''caf%C3%A9.jpg\")) NIL NIL) \"MIXED\") BODY[HEADER.FIELDS (FROM SUBJECT DATE)] {76}\r\n".utf8))
        resp.append(Data("From: =?UTF-8?Q?Jos=C3=A9?= <a@b.com>\r\nSubject: =?UTF-8?B?UHJvdmEgw6g=?=\r\n\r\n".utf8))
        resp.append(Data(")\r\n".utf8))
        let v = try IMAPParser.values(resp)
        let a = try XCTUnwrap(IMAPParser.fetchAttributes(v))
        XCTAssertEqual(a["UID"]?.text, "4900")
        XCTAssertEqual(a["RFC822.SIZE"]?.text, "900000")
        let files = IMAPParser.filenames(try XCTUnwrap(a["BODYSTRUCTURE"]))
        XCTAssertEqual(files, ["foto1.jpg", "café.jpg"])
        let key = try XCTUnwrap(a.keys.first { $0.hasPrefix("BODY[HEADER") })
        let h = MIME.headers(try XCTUnwrap(a[key]?.data))
        XCTAssertEqual(MIME.decodeEncodedWords(h["from"] ?? ""), "José <a@b.com>")
        XCTAssertEqual(MIME.decodeEncodedWords(h["subject"] ?? ""), "Prova è")
    }

    func testLiteralLength() {
        XCTAssertEqual(IMAPParser.literalLength(Data("* 1 FETCH (BODY[] {1234}\r\n".utf8)), 1234)
        XCTAssertNil(IMAPParser.literalLength(Data("C1 OK done\r\n".utf8)))
    }

    func testList() throws {
        let v = try IMAPParser.values(Data("* LIST (\\All \\HasNoChildren) \"/\" \"[Gmail]/Tutti i messaggi\"\r\n".utf8))
        XCTAssertEqual(v[1].text, "LIST")
        XCTAssertEqual(v[2].items.compactMap { $0.text }, ["\\All", "\\HasNoChildren"])
        XCTAssertEqual(v[4].text, "[Gmail]/Tutti i messaggi")
        let folder = IMAPFolder(name: v[4].text!, flags: v[2].items.compactMap { $0.text })
        XCTAssertTrue(folder.has("\\all"))
    }

    func testMIMEAttachments() {
        let msg = """
        From: a@b.com\r
        Subject: test\r
        Content-Type: multipart/mixed; boundary="XYZ"\r
        \r
        --XYZ\r
        Content-Type: text/plain\r
        \r
        hello\r
        --XYZ\r
        Content-Type: application/pdf; name="deck.pdf"\r
        Content-Disposition: attachment; filename="deck.pdf"\r
        Content-Transfer-Encoding: base64\r
        \r
        SGVsbG8g\r
        V29ybGQ=\r
        --XYZ\r
        Content-Type: text/plain\r
        Content-Disposition: attachment;\r
         filename*=utf-8''note%20%C3%A8.txt\r
        Content-Transfer-Encoding: quoted-printable\r
        \r
        caf=C3=A9 =\r
        bar\r
        --XYZ--\r

        """
        let parts = MIME.attachments(in: Data(msg.utf8))
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[0].name, "deck.pdf")
        XCTAssertEqual(String(data: parts[0].data, encoding: .utf8), "Hello World")
        XCTAssertEqual(parts[1].name, "note è.txt")
        XCTAssertEqual(String(data: parts[1].data, encoding: .utf8), "café bar")
    }

    func testSafeNameAndChunks() {
        XCTAssertEqual(MailService.safeName("a/b:c?"), "a-b-c-")
        XCTAssertEqual([1, 2, 3, 4, 5].chunked(2).count, 3)
    }
}
