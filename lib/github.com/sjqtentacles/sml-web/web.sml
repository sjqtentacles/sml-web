(* web.sml -- the umbrella app wiring router + middleware + negotiation. *)

structure Web :> WEB =
struct
  type request = Http.request
  type response = Http.response

  type app = { handler : request -> response }

  fun make { middleware, routes, notFound } =
    let
      val router = Router.make routes
      val base : request -> response =
        fn req => Router.dispatch router notFound req
      val handler = Middleware.compose middleware base
    in
      { handler = handler }
    end

  fun run (app : app) req = #handler app req

  fun isBlank s = List.all Char.isSpace (String.explode s)

  (* Decode the message framing: Http.parseRequest leaves the bytes after the
     head as they are. A decoded chunked body no longer matches its
     Transfer-Encoding, so that header is rewritten (RFC 9112 7.1.3) and a
     handler that decodes again gets the same body. NONE on bad framing. *)
  fun decodeFraming ({ method, target, version, headers, body } : request) =
    let
      val te = "Transfer-Encoding"
      fun trim s =
        Substring.string
          (Substring.dropl Char.isSpace (Substring.dropr Char.isSpace (Substring.full s)))
      val codings =
        case Headers.getCombined headers te of
            NONE => []
          | SOME v => List.map trim (String.fields (fn c => c = #",") v)
      fun isChunked c = String.map Char.toLower c = "chunked"
      val headers =
        if List.null codings then headers
        else Headers.set headers te (String.concatWith ", " codings)
      (* a chunk size beyond the default int raises Overflow in sml-http *)
      val decoded = Http.decodeBody headers body handle Overflow => NONE
      fun reframed body =
        if not (List.exists isChunked codings) then headers
        else
          let
            val hs = Headers.set headers "Content-Length" (Int.toString (String.size body))
          in
            case List.filter (not o isChunked) codings of
                [] => Headers.remove hs te
              | rest => Headers.set hs te (String.concatWith ", " rest)
          end
    in
      Option.map
        (fn b => { method = method, target = target, version = version
                 , headers = reframed b, body = b })
        decoded
    end

  fun runString app raw =
    Option.map (run app) (Option.mapPartial decodeFraming (Http.parseRequest raw))

  (* Repeated field lines form one comma-separated list (RFC 9110 5.3). NONE
     when the field is absent, SOME "" when every line of it is blank. *)
  fun listHeader (req : request) name =
    if Headers.has (#headers req) name
    then SOME (String.concatWith ", "
                 (List.filter (not o isBlank) (Headers.getAll (#headers req) name)))
    else NONE

  fun headerOr req name = Option.getOpt (listHeader req name, "")

  fun negotiateMedia req offers =
    Negotiate.acceptMedia { header = headerOr req "accept", offers = offers }

  fun negotiateLanguage req offers =
    Negotiate.acceptLanguage { header = headerOr req "accept-language", offers = offers }

  fun negotiateEncoding req offers =
    let
      (* An empty field asks for no content coding (RFC 9110 12.5.3), but
         sml-negotiate reads "" as "no preference", which is right only for an
         absent field. *)
      val header =
        case listHeader req "accept-encoding" of
            NONE => ""
          | SOME "" => "identity"
          | SOME v => v
    in Negotiate.acceptEncoding { header = header, offers = offers } end
end
