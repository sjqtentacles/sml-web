(* test.sml -- end-to-end sml-web tests over hand-built requests. *)

structure WebTests =
struct
  open Harness

  fun rawReq method target headers =
    let
      val hdrLines = String.concat (List.map (fn (k, v) => k ^ ": " ^ v ^ "\r\n") headers)
    in
      method ^ " " ^ target ^ " HTTP/1.1\r\n" ^ hdrLines ^ "\r\n"
    end

  (* Parse a JSON document, treating a parse error as a caught failure so a
     boundary that used to crash surfaces as a normal FAIL rather than an
     uncaught exception aborting the run. *)
  fun parseJsonOpt s =
    case Json.parseJson s of
        CharParsec.Ok v => SOME v
      | CharParsec.Err _ => NONE

  fun run () =
    let
      val log = ref ([] : string list)

      val home : Router.handler = fn _ => fn _ => Http.text 200 "home"
      val showUser : Router.handler =
        fn _ => fn params =>
          Http.text 200 ("user " ^ (case List.find (fn (k,_) => k = "id") params of
                                        SOME (_, v) => v | NONE => "?"))
      val createUser : Router.handler = fn _ => fn _ => Http.text 201 "created"

      val app =
        Web.make
          { middleware =
              [ Middleware.logTo log
                  (fn (rq, rs) => #method rq ^ " " ^ #target rq ^ " " ^ Int.toString (#status rs))
              , Middleware.catchErrors (fn _ => Http.text 500 "err")
              , Middleware.addHeader "X-Powered-By" "sml-web" ]
          , routes =
              [ Router.get "/" home
              , Router.get "/users/:id" showUser
              , Router.post "/users" createUser ]
          , notFound = fn _ => Http.text 404 "not found" }

      fun req method target headers = valOf (Web.runString app (rawReq method target headers))

      (* ---- routing ---- *)
      val () = section "routing"
      val () = checkInt "root" (200, #status (req "GET" "/" []))
      val () = checkString "root body" ("home", #body (req "GET" "/" []))
      val () = checkString "param capture" ("user 42", #body (req "GET" "/users/42" []))
      val () = checkInt "post create" (201, #status (req "POST" "/users" []))
      val () = checkInt "unknown -> 404" (404, #status (req "GET" "/nope" []))
      val () = checkInt "wrong method -> 404" (404, #status (req "DELETE" "/" []))

      (* ---- header injection through a decoded parameter ---- *)
      val () = section "response head injection"
      val goApp =
        Web.make
          { middleware = [ Middleware.addHeader "X-Powered-By" "sml-web" ]
          , routes = [ Router.get "/go/:to" (fn _ => fn params =>
              case params of
                  (_, to) :: _ => Http.redirect ("/u/" ^ to)
                | [] => Http.text 500 "no parameter") ]
          , notFound = fn _ => Http.text 404 "not found" }
      fun wire target =
        Http.serializeResponseChecked (valOf (Web.runString goApp (rawReq "GET" target [])))
      val () = checkBool "CR LF from a parameter is not serialized"
        (true, wire "/go/x%0d%0aSet-Cookie:%20a=b" = NONE)
      val () = checkBool "nor a bare LF" (true, wire "/go/x%0aSet-Cookie:%20a=b" = NONE)
      val () = checkBool "nor a bare CR" (true, wire "/go/x%0dSet-Cookie:%20a=b" = NONE)
      val () = checkBool "a harmless escape is serialized"
        (true, case wire "/go/a%20b" of
                   SOME s => String.isSubstring "\r\nLocation: /u/a b\r\n" s
                 | NONE => false)

      (* ---- middleware applied through the app ---- *)
      val () = section "middleware"
      val r = req "GET" "/" []
      val () = checkBool "powered-by header present"
        (true, Headers.get (#headers r) "x-powered-by" = SOME "sml-web")
      val () = checkBool "log captured all requests so far"
        (true, List.length (!log) > 0)
      val () = checkString "last log line"
        ("GET / 200", List.last (!log))

      (* ---- malformed input ---- *)
      val () = section "parsing"
      val () = checkBool "malformed request -> NONE"
        (true, not (isSome (Web.runString app "garbage\r\n\r\n")))

      (* ---- negotiation helpers ---- *)
      val () = section "negotiation"
      val accReq = valOf (Http.parseRequest
        (rawReq "GET" "/" [("Accept", "text/html;q=0.8, application/json")]))
      val () = checkBool "media picks json"
        (true, Web.negotiateMedia accReq ["text/html", "application/json"]
               = SOME "application/json")
      val langReq = valOf (Http.parseRequest
        (rawReq "GET" "/" [("Accept-Language", "fr-CH, fr;q=0.9, en;q=0.8")]))
      val () = checkBool "language picks fr"
        (true, Web.negotiateLanguage langReq ["en", "fr"] = SOME "fr")
      val encReq = valOf (Http.parseRequest
        (rawReq "GET" "/" [("Accept-Encoding", "gzip, deflate;q=0.5")]))
      val () = checkBool "encoding picks gzip"
        (true, Web.negotiateEncoding encReq ["gzip", "deflate"] = SOME "gzip")
      val noAcceptReq = valOf (Http.parseRequest (rawReq "GET" "/" []))
      val () = checkBool "media wildcard fallback when no Accept"
        (true, Web.negotiateMedia noAcceptReq ["text/html"] = SOME "text/html")

      (* repeated lines of one field are a single list *)
      fun parsed headers = valOf (Http.parseRequest (rawReq "GET" "/" headers))
      fun pick NONE = "none" | pick (SOME s) = s
      val () = checkString "second Accept line counts"
        ("application/json",
         pick (Web.negotiateMedia
                 (parsed [("Accept", "text/html;q=0.1"), ("Accept", "application/json")])
                 ["text/html", "application/json"]))
      val () = checkString "second Accept-Language line counts"
        ("fr",
         pick (Web.negotiateLanguage
                 (parsed [("Accept-Language", "en;q=0.1"), ("Accept-Language", "fr")])
                 ["en", "fr"]))
      val () = checkString "second Accept-Encoding line counts"
        ("gzip",
         pick (Web.negotiateEncoding
                 (parsed [("Accept-Encoding", "br"), ("Accept-Encoding", "gzip")])
                 ["gzip", "identity"]))
      val () = checkString "blank Accept lines are no preference"
        ("text/html",
         pick (Web.negotiateMedia (parsed [("Accept", ""), ("Accept", "")])
                 ["text/html", "application/json"]))

      (* an empty Accept-Encoding asks for no coding; an absent one accepts any *)
      fun coding headers offers = pick (Web.negotiateEncoding (parsed headers) offers)
      val () = checkString "empty Accept-Encoding picks identity"
        ("identity", coding [("Accept-Encoding", "")] ["gzip", "identity"])
      val () = checkString "empty Accept-Encoding without an identity offer"
        ("none", coding [("Accept-Encoding", "")] ["gzip"])
      val () = checkString "absent Accept-Encoding picks the first offer"
        ("gzip", coding [] ["gzip", "identity"])

      (* ---- message framing ---- *)
      val () = section "request body"
      val echoApp =
        Web.make
          { middleware = []
          , routes =
              [ Router.post "/echo" (fn rq => fn _ => Http.text 200 (#body rq))
              , Router.post "/limited" (fn rq => fn _ =>
                  Middleware.limitBody 5 (fn r => Http.text 200 (#body r)) rq)
              , Router.post "/framing" (fn rq => fn _ => Http.text 200
                  (pick (Headers.get (#headers rq) "Transfer-Encoding") ^ "/"
                   ^ pick (Headers.get (#headers rq) "Content-Length") ^ "/"
                   ^ pick (Http.decodeBody (#headers rq) (#body rq)))) ]
          , notFound = fn _ => Http.text 404 "nf" }
      fun post target headers body =
        (case Web.runString echoApp (rawReq "POST" target headers ^ body) of
             NONE => "NONE" | SOME res => #body res)
        handle _ => "raised"
      val chunked = [("Transfer-Encoding", "chunked")]
      val hello = "5\r\nhello\r\n0\r\n\r\n"
      val () = checkString "chunked body is decoded" ("hello", post "/echo" chunked hello)
      val () = checkString "limitBody counts decoded bytes" ("hello", post "/limited" chunked hello)
      val () = checkString "headers match the decoded body"
        ("none/5/hello", post "/framing" chunked hello)
      val () = checkString "other transfer codings stay listed"
        ("gzip/5/hello", post "/framing" [("Transfer-Encoding", "gzip, chunked")] hello)
      val () = checkString "chunked on a second header line"
        ("hello", post "/echo" (("Transfer-Encoding", "gzip") :: chunked) hello)
      val () = checkString "truncated chunk -> NONE" ("NONE", post "/echo" chunked "5\r\nhel")
      val () = checkString "chunk size past 32 bits -> NONE"
        ("NONE", post "/echo" chunked "FFFFFFFF\r\nhel\r\n0\r\n\r\n")
      val () = checkString "chunk size past 64 bits -> NONE"
        ("NONE", post "/echo" chunked "FFFFFFFFFFFFFFFFFF\r\nhel\r\n0\r\n\r\n")
      val () = checkString "exact Content-Length" ("hello", post "/echo" [("Content-Length", "5")] "hello")
      val () = checkString "bytes past Content-Length are cut"
        ("hel", post "/echo" [("Content-Length", "3")] "hello")
      val () = checkString "body shorter than Content-Length -> NONE"
        ("NONE", post "/echo" [("Content-Length", "6")] "hello")
      val () = List.app
        (fn v => checkString ("Content-Length '" ^ v ^ "' -> NONE")
                   ("NONE", post "/echo" [("Content-Length", v)] "hello"))
        ["-3", "~3", "+5", "5abc", "0x5", "", "5, 3", "99999999999999999999"]
      val () = checkString "Content-Length lines that differ -> NONE"
        ("NONE", post "/echo" [("Content-Length", "5"), ("Content-Length", "3")] "hello")
      val () = checkString "Content-Length lines that agree"
        ("none/3/hel", post "/framing" [("Content-Length", "3"), ("Content-Length", "3")] "hello")
      val () = checkString "chunked before another coding -> NONE"
        ("NONE", post "/echo" [("Transfer-Encoding", "chunked, gzip")] hello)
      val () = checkString "chunked twice -> NONE"
        ("NONE", post "/echo" [("Transfer-Encoding", "chunked, chunked")] hello)
      val () = checkString "chunked with a parameter -> NONE"
        ("NONE", post "/echo" [("Transfer-Encoding", "chunked;x")] hello)
      val () = checkString "empty list elements are skipped"
        ("none/5/hello", post "/framing" [("Transfer-Encoding", "chunked, ")] hello)
      val () = checkString "chunked overrides Content-Length"
        ("none/5/hello", post "/framing" (("Content-Length", "3") :: chunked) hello)
      val () = checkString "a coding other than chunked: body as is"
        ("hello", post "/echo" [("Transfer-Encoding", "gzip")] "hello")
      val () = checkString "no framing header: body as is" ("hello", post "/echo" [] "hello")

      (* ---- error handling through stack ---- *)
      val () = section "errors"
      val boomApp =
        Web.make
          { middleware = [ Middleware.catchErrors (fn _ => Http.text 500 "caught") ]
          , routes = [ Router.get "/boom" (fn _ => fn _ => raise Fail "kaboom") ]
          , notFound = fn _ => Http.text 404 "nf" }
      val () = checkInt "handler exception -> 500"
        (500, #status (valOf (Web.runString boomApp (rawReq "GET" "/boom" []))))
      val () = checkString "error body" ("caught",
        #body (valOf (Web.runString boomApp (rawReq "GET" "/boom" []))))

      (* ---- JSON large-integer boundary (JInt is IntInf.int) ----
         A request/response integer past 2^31 (e.g. a millisecond timestamp or a
         64-bit id) must flow through the web stack's vendored sml-json/sml-forms
         without crashing and without losing digits. Before JInt was widened to
         IntInf.int this value overflowed under MLton (fixed-width 32-bit default
         int); it renders identically under MLton and Poly/ML (fixed-width 63-bit
         default int) because IntInf is arbitrary precision on both. *)
      val () = section "json integers"
      val bigStr = "1700000000000"                (* > 2^31 (2147483648) *)
      val body = "{\"id\": " ^ bigStr ^ ", \"name\": \"ada\"}"

      (* Parses without crashing (old int-typed JInt could not represent it). *)
      val parsed = parseJsonOpt body
      val () = checkBool "large int parses (no overflow crash)" (true, isSome parsed)
      val doc = valOf parsed

      (* The AST carries the exact IntInf value. *)
      val idJInt =
        case doc of
            Json.JObj kvs =>
              (case List.find (fn (k, _) => k = "id") kvs of
                   SOME (_, v) => v | NONE => Json.JNull)
          | _ => Json.JNull
      val () = checkBool "id is a JInt"
        (true, case idJInt of Json.JInt _ => true | _ => false)
      val () = checkString "large int preserved losslessly in AST"
        (bigStr, case idJInt of Json.JInt n => IntInf.toString n | _ => "")

      (* Serializing back out is lossless (no scientific notation, no truncation). *)
      val () = checkBool "large int survives serialize round-trip"
        (true, String.isSubstring bigStr (JsonPretty.toString doc))

      (* Flattening through sml-forms (the vendored JInt -> IntInf.toString site)
         yields the value verbatim, usable as a form/query field. *)
      val src = Forms.fromJson doc
      val () = checkBool "forms flattens large JInt losslessly"
        (true, src "id" = SOME bigStr)

      (* asInt narrows only when the value fits this compiler's Int; a JStr is
         never an int. This guards the recommended replacement for `JInt n`. *)
      val () = checkBool "asInt narrows a small JInt"
        (true, Json.asInt (Json.JInt 7) = SOME 7)
      val () = checkBool "asInt rejects a non-integer"
        (true, Json.asInt (Json.JStr "x") = NONE)
    in
      ()
    end
end
