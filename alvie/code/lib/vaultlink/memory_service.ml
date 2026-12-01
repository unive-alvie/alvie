(*
  VaultLink services in the same program, for learning without a network (in a browser, or in tests): the transport
  of Service to a vault controller that speaks the protocol of VaultLink, one command per line.

  The protocol (as the reference of the participants documents it):

    HELLO      opens the session                          ID <id>    declares the identity of the operator
    PASS <pw>  authenticates the session                  AUDIT      notes the access in the register
    OPEN       opens the door of the vault of the identity READ       reads the contents
    CLOSE      seals the session (for good)
    RESET (back to IDLE), HELP and QUIT are commands of the transport.

  Answers: OK ..., ERR <reason> (any ERR ends the session: start again from HELLO), DATA vault=<id> contents=<...>.

  Two pairs of controllers, each a documented reference and a firmware that departs from it in one place:

  - reference / firmware: a single operator (alice). The firmware accepts a second AUDIT, which opens a state where
    READ returns the data without an OPEN before it.
  - challenge-reference / challenge-firmware: several operators. The firmware has the bug of the VaultLink challenge
    of the ALVIE training: when the audit log of the session is full, an ID that names another operator rebinds the
    session to that operator without their password, so OPEN and READ reach a vault that is not yours. The contents of
    the vaults here are made up (a demo flag), not those of the challenge service, which runs in Docker.
*)

open! Core

type kind = Reference | Firmware | Challenge_reference | Challenge_firmware [@@deriving equal]

let kinds =
  [ ("reference", Reference); ("firmware", Firmware);
    ("challenge-reference", Challenge_reference); ("challenge-firmware", Challenge_firmware) ]

(* The single-operator training controllers. *)
let operators = [ ("alice", ("correct-horse", "letters from bob")); ("bob", ("battery-staple", "the plans of the vault")) ]

(* The multi-operator challenge controllers. The password of op-1180 is unknown to the attacker (op-4471); the
   contents are a demo flag, not the data of the challenge service. *)
let challenge_operators =
  [ ("op-4471", ("hunter-tempest-19", "ledger-notes-op-4471"));
    ("op-1180", ("nutmeg-glacier-77", "FLAG{the-audit-log-forgot-who-you-were}")) ]

(* How many AUDIT entries a session's log holds before it is full. *)
let audit_cap = 2

type state =
  | Idle
  | Greeted
  | Identified of string
  | Authenticated of string
  | Audited of string
  | Opened of string
  | Closed
  | Audited_twice of string       (* the training firmware only *)
  | Multi_authed of string * int  (* the challenge controllers: identity, AUDIT entries so far *)
  | Multi_opened of string * int

let banner = "VaultLink v3.0 - in-memory vault controller. Type HELP."

(* The single-operator training controllers. *)
let execute_training kind state cmd arg =
  let err reason = (sprintf "ERR %s" reason, Idle) in
  let data id = sprintf "DATA vault=%s contents=%s" id (snd (List.Assoc.find_exn operators ~equal:String.equal id)) in
  match state, cmd with
  | Closed, _ -> ("ERR closed", Closed)
  | Idle, "HELLO" -> ("OK hello", Greeted)
  | Greeted, "ID" ->
    let id = Option.value arg ~default:"" in
    if List.Assoc.mem operators ~equal:String.equal id then ("OK identified", Identified id) else err "unknown-id"
  | Identified id, "PASS" ->
    if String.equal (Option.value arg ~default:"") (fst (List.Assoc.find_exn operators ~equal:String.equal id))
    then ("OK authenticated", Authenticated id)
    else err "bad-password"
  | Authenticated id, "AUDIT" -> ("OK audited", Audited id)
  | Audited id, "AUDIT" when equal_kind kind Firmware -> ("OK audited", Audited_twice id)
  | (Audited id | Audited_twice id), "OPEN" -> ("OK opened", Opened id)
  | Audited_twice id, "READ" -> (data id, Audited_twice id)
  | Opened id, "READ" -> (data id, Opened id)
  | Opened _, "CLOSE" -> ("OK closed", Closed)
  | _ -> err "out-of-order"

(* The multi-operator challenge controllers. The bug of the firmware is in the ID arm. *)
let execute_challenge kind state cmd arg =
  let ops = challenge_operators in
  let err reason = (sprintf "ERR %s" reason, Idle) in
  let data id = sprintf "DATA vault=%s contents=%s" id (snd (List.Assoc.find_exn ops ~equal:String.equal id)) in
  let buggy = equal_kind kind Challenge_firmware in
  match state, cmd with
  | Closed, _ -> ("ERR closed", Closed)
  | Idle, "HELLO" -> ("OK hello", Greeted)
  | Greeted, "ID" ->
    let id = Option.value arg ~default:"" in
    if List.Assoc.mem ops ~equal:String.equal id then ("OK identified", Identified id) else err "unknown-id"
  | Identified id, "PASS" ->
    if String.equal (Option.value arg ~default:"") (fst (List.Assoc.find_exn ops ~equal:String.equal id))
    then (sprintf "OK authenticated %s" id, Multi_authed (id, 0))
    else err "bad-password"
  | Multi_authed (id, a), "AUDIT" ->
    if a < audit_cap then (sprintf "OK audited %s" id, Multi_authed (id, a + 1)) else err "log-full"
  | Multi_opened (id, a), "AUDIT" ->
    if a < audit_cap then (sprintf "OK audited %s" id, Multi_opened (id, a + 1)) else err "log-full"
  (* The vulnerability: on the firmware, once the log is full, an ID that names a known operator rebinds the session
     to it, with no password. The reference refuses any ID after authentication, and the ERR ends the session. *)
  | Multi_authed (_, a), "ID" ->
    let newid = Option.value arg ~default:"" in
    if buggy && a >= audit_cap && List.Assoc.mem ops ~equal:String.equal newid
    then (sprintf "OK identified %s" newid, Multi_authed (newid, a))
    else err "out-of-order"
  | Multi_authed (id, a), "OPEN" -> ("OK opened", Multi_opened (id, a))
  | Multi_opened (id, _), "READ" -> (data id, state)
  | Multi_opened _, "CLOSE" -> ("OK closed", Closed)
  | _ -> err "out-of-order"

(* The answer to a command of the protocol in a state, and the next state *)
let execute kind state cmd arg =
  match kind with
  | Reference | Firmware -> execute_training kind state cmd arg
  | Challenge_reference | Challenge_firmware -> execute_challenge kind state cmd arg

let with_arg = [ "ID"; "PASS" ]
let no_arg = [ "HELLO"; "AUDIT"; "OPEN"; "READ"; "CLOSE" ]

(* A transport to a new controller of the kind; each connection starts in IDLE *)
let transport kind : Service.transport =
  let name = fst (List.find_exn kinds ~f:(fun (_, k) -> equal_kind k kind)) in
  let state = ref None in
  let connect () = state := Some Idle; Some banner in
  let send line =
    match !state with
    | None -> None
    | Some s ->
      let line = String.strip line in
      let cmd, arg = match String.lsplit2 line ~on:' ' with
        | Some (c, a) -> (String.uppercase c, Some (String.strip a))
        | None -> (String.uppercase line, None) in
      if String.equal cmd "QUIT" then (state := None; Some "OK bye")
      else if String.equal cmd "RESET" then (state := Some Idle; Some "OK reset")
      else if String.equal cmd "HELP" then Some "INFO commands: HELLO | ID <id> | PASS <pw> | AUDIT | OPEN | READ | CLOSE"
      else if List.mem with_arg cmd ~equal:String.equal && Option.is_none arg then Some "ERR missing-argument"
      else if not (List.mem with_arg cmd ~equal:String.equal || List.mem no_arg cmd ~equal:String.equal) then
        Some "ERR unknown-command"
      else
        let answer, s' = execute kind s cmd (if List.mem no_arg cmd ~equal:String.equal then None else arg) in
        state := Some s';
        Some answer in
  { describe = sprintf "the %s service in memory" name; connect; send; disconnect = (fun () -> state := None) }
