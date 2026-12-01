(*
  VaultLink services in the same program, for learning without a network (in a browser, or in tests): the transport
  of Service to a vault controller that speaks the protocol of VaultLink, one command per line.

  The protocol (as the reference of the participants documents it):

    HELLO      opens the session                          ID <id>    declares the identity of the operator
    PASS <pw>  authenticates the session                  AUDIT      notes the access in the register
    OPEN       opens the door of the vault of the identity READ       reads the contents
    CLOSE      seals the session (for good)
    RESET (back to IDLE), HELP and QUIT are commands of the transport.

  Answers: OK, ERR (any ERR ends the session: start again from HELLO), DATA vault=<id> contents=<...>.

  Two pairs of controllers, each a documented reference and a firmware that departs from it in one place:

  - reference / firmware: a single operator (alice). The firmware accepts a second AUDIT, which opens a state where
    READ returns the data without an OPEN before it.
  - challenge-reference / challenge-firmware: the controllers of the VaultLink challenge of the ALVIE training, ported
    from the challenge's own server (challenge/vault_session.py, VAULT_AUDIT_SLOTS = 2). Several operators; the audit
    log of the current operation holds a fixed number of entries. The bug of the firmware: once the log is full, the
    next ID is refused but the firmware's maintenance branch rebinds the session to that identity and marks it
    authenticated, so an operator reads another operator's vault with no password. The refusal changes the state, so
    it also escapes the fail-closed rule that every other ERR ends the session. The contents of the vaults here are a
    made-up demo flag, not the data of the challenge service, which runs in Docker.
*)

open! Core

type kind = Reference | Firmware | Challenge_reference | Challenge_firmware [@@deriving equal]

let kinds =
  [ ("reference", Reference); ("firmware", Firmware);
    ("challenge-reference", Challenge_reference); ("challenge-firmware", Challenge_firmware) ]

(* The single-operator training controllers. *)
let operators = [ ("alice", ("correct-horse", "letters from bob")); ("bob", ("battery-staple", "the plans of the vault")) ]

(* The multi-operator challenge controllers (challenge/vault_session.py). The password of op-1180 is unknown to the
   attacker (op-4471), long and random; the contents are a made-up demo flag, not the data of the challenge service. *)
let challenge_operators =
  [ ("op-4471", ("hunter-tempest-19", "ledger-notes-op-4471"));
    ("op-1180", ("8f3c1a90-4d2e-4b77-9a51-c0e6b2d84f13", "FLAG{the-audit-log-forgot-who-you-were}")) ]

(* VAULT_AUDIT_SLOTS of the training: how many AUDIT entries the current operation's log holds before it is full. *)
let audit_slots = 2

(* The stage of a challenge session, as challenge/vault_session.py. *)
type cstage = C_idle | C_session | C_ident | C_authed | C_opened | C_sealed

type state =
  | Idle
  | Greeted
  | Identified of string
  | Authenticated of string
  | Audited of string
  | Opened of string
  | Closed
  | Audited_twice of string                 (* the training firmware only *)
  | Challenge of cstage * string option * int  (* challenge controllers: stage, identity, AUDIT slots used *)

let banner = "VaultLink v3.0 - in-memory vault controller. Type HELP."

(* The initial state of a controller of the kind. *)
let initial = function
  | Reference | Firmware -> Idle
  | Challenge_reference | Challenge_firmware -> Challenge (C_idle, None, 0)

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

(* The multi-operator challenge controllers, a port of challenge/vault_session.py. Answers are the bare "OK" and
   "ERR" of that server. [spec] is its spec_model: the documented controller has no rebind and no finite log. *)
let execute_challenge ~spec state cmd arg =
  let ops = challenge_operators in
  let ch stage id slots = Challenge (stage, id, slots) in
  let st = match state with Challenge (s, id, n) -> (s, id, n) | _ -> (C_idle, None, 0) in
  let stage, identity, slots = st in
  let ok s = ("OK", s) in
  let data id = sprintf "DATA vault=%s contents=%s" id (snd (List.Assoc.find_exn ops ~equal:String.equal id)) in
  let out, next =
    match stage, cmd with
    | C_idle, "HELLO" -> ok (ch C_session None 0)
    | _, "HELLO" -> ("ERR", state)
    | _, "ID" ->
      let id = Option.value arg ~default:"" in
      if not (List.Assoc.mem ops ~equal:String.equal id) then ("ERR", state)  (* unknown account *)
      else (match stage with
        | C_session -> ok (ch C_ident (Some id) 0)
        | C_ident when (not spec) && slots >= audit_slots ->
          (* >>> the bug <<< the log is full: the refusal rebinds the identity and marks it authenticated, and because
             it changes the state it escapes the fail-closed rule below. *)
          ("ERR", ch C_authed (Some id) 0)
        | _ -> ("ERR", state))
    | C_ident, "PASS" ->
      let id = Option.value identity ~default:"" in
      if String.equal (Option.value arg ~default:"") (fst (List.Assoc.find_exn ops ~equal:String.equal id))
      then ok (ch C_authed (Some id) 0)
      else ("ERR", state)  (* wrong password: fail-closed resets it below *)
    | _, "PASS" -> ("ERR", state)
    | (C_idle | C_sealed), "AUDIT" -> ("ERR", state)
    | C_ident, "AUDIT" ->
      if spec then ok state                              (* the spec declares no limit *)
      else if slots >= audit_slots then ("ERR", state)   (* the operation's log is full *)
      else ok (ch C_ident identity (slots + 1))
    | _, "AUDIT" -> ok state                             (* no operation in progress: the entry is dropped *)
    | C_authed, "OPEN" -> ok (ch C_opened identity slots)
    | _, "OPEN" -> ("ERR", state)
    | C_opened, "READ" -> (data (Option.value identity ~default:""), state)
    | _, "READ" -> ("ERR", state)
    | C_opened, "CLOSE" -> ok (ch C_sealed None slots)
    | _, "CLOSE" -> ("ERR", state)
    | _, _ -> ("ERR", state)
  in
  (* fail-closed: an ERR that did not change the state ends the session (back to IDLE). The bug's ERR changed it. *)
  let equal_state a b = match a, b with
    | Challenge (s1, i1, n1), Challenge (s2, i2, n2) ->
      phys_equal s1 s2 && Option.equal String.equal i1 i2 && n1 = n2
    | _ -> false in
  if String.equal out "ERR" && equal_state next state then (out, Challenge (C_idle, None, 0)) else (out, next)

(* The answer to a command of the protocol in a state, and the next state *)
let execute kind state cmd arg =
  match kind with
  | Reference | Firmware -> execute_training kind state cmd arg
  | Challenge_reference -> execute_challenge ~spec:true state cmd arg
  | Challenge_firmware -> execute_challenge ~spec:false state cmd arg

let with_arg = [ "ID"; "PASS" ]
let no_arg = [ "HELLO"; "AUDIT"; "OPEN"; "READ"; "CLOSE" ]

(* A transport to a new controller of the kind; each connection starts in the kind's initial state *)
let transport kind : Service.transport =
  let name = fst (List.find_exn kinds ~f:(fun (_, k) -> equal_kind k kind)) in
  let state = ref None in
  let connect () = state := Some (initial kind); Some banner in
  let send line =
    match !state with
    | None -> None
    | Some s ->
      let line = String.strip line in
      let cmd, arg = match String.lsplit2 line ~on:' ' with
        | Some (c, a) -> (String.uppercase c, Some (String.strip a))
        | None -> (String.uppercase line, None) in
      if String.equal cmd "QUIT" then (state := None; Some "OK bye")
      else if String.equal cmd "RESET" then (state := Some (initial kind); Some "OK reset")
      else if String.equal cmd "HELP" then Some "INFO commands: HELLO | ID <id> | PASS <pw> | AUDIT | OPEN | READ | CLOSE"
      else if List.mem with_arg cmd ~equal:String.equal && Option.is_none arg then Some "ERR missing-argument"
      else if not (List.mem with_arg cmd ~equal:String.equal || List.mem no_arg cmd ~equal:String.equal) then
        Some "ERR unknown-command"
      else
        let answer, s' = execute kind s cmd (if List.mem no_arg cmd ~equal:String.equal then None else arg) in
        state := Some s';
        Some answer in
  { describe = sprintf "the %s service in memory" name; connect; send; disconnect = (fun () -> state := None) }
