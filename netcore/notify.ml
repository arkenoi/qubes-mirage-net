(* Connection notifications, as liteqube's core-net sends them with
   NetworkManager (2.Network/default.first: liteqube-wifi-monitor-state,
   liteqube.WifiMonitor, liteqube.WifiRequestAP). dom0's liteqube.SignalWifi
   gets ST-0 and AP- (no network) when the link goes down, ST-30 while
   there is a link but no lease, and AP-<name> then ST-100 once a lease (or
   a static address) is held. Those are liteqube's calls for WiFi; LN-1
   before them and LN-0 after them say that it is a cable, which
   liteqube's tray icon shows. Only if a name is given (--net-name) does the
   Tor qube's liteqube.TorSetAP get <name> then: liteqube's core-tor stops
   Tor and deletes its state (guards, cached directory) when the name
   differs from the one it has stored (/rw/config/tor/ap). It was meant to
   keep a copy per name, but liteqube never saves one. If the uplink cannot
   be brought up, dom0's liteqube.Error gets the reason.

   A state goes out once it has held [debounce], so a link glitch, or a
   lease confirmed at once after the link comes back, sends nothing; in the
   first [boot_grace] only "connected" goes out, so a normal boot shows one
   popup. Each state sent costs a token: [burst] of them, one more every
   [refill]; with none left, the latest state waits for one. So a flapping
   cable or a hostile DHCP server cannot turn into a flood of qrexec calls
   and popups in dom0. A dom0 service whose qrexec policy refuses us is not
   called again: dom0 shows a popup for a refusal under a plain deny (or no
   rule at all). A refused TorSetAP is only logged: under the policy
   lq-mirage-net.sh installs, the Tor qube refuses without a popup while it
   is not running (allow autostart=no), and gets the name with the next
   "connected". Its own liteqube.WifiRequestAP at its boot, to core-net,
   does not reach core-net-u (refused while switched, and core-net-u takes
   calls from dom0 only); with the name it has stored, a TorSetAP it
   misses changes nothing.

   New for qubes-mirage-net. *)

open Lwt.Syntax

let src = Logs.Src.create "notify" ~doc:"Connection notifications (liteqube.SignalWifi)"

module Log = (val Logs.src_log src : Logs.LOG)

type state = Disconnected | Connecting | Connected

let state_name = function
  | Disconnected -> "disconnected"
  | Connecting -> "connecting"
  | Connected -> "connected"

type result = [ `Ok | `Denied | `Error of string ]

(* Times in nanoseconds. *)
type config = {
  name : string;  (** the network, in AP-<name> (and TorSetAP+<name>) *)
  tor : string option;  (** the qube that gets liteqube.TorSetAP+<name>; None: no TorSetAP *)
  debounce : int64;  (** a state must hold this long before it is sent *)
  boot_grace : int64;  (** from start, while only "connected" is sent *)
  burst : int;  (** states sent back to back at most *)
  refill : int64;  (** then one more every so long *)
  ap_interval : int64;  (** between answers to liteqube.WifiRequestAP, at least *)
  call_timeout : int64;  (** a qrexec call that takes longer has failed *)
}

let sec n = Int64.mul (Int64.of_int n) 1_000_000_000L

let default_config =
  {
    name = "Ethernet";
    tor = None;
    debounce = sec 3;
    boot_grace = sec 15;
    burst = 4;
    refill = sec 15;
    ap_interval = sec 10;
    call_timeout = sec 20;
  }

(* Qubes passes a service argument only if it is made of these. *)
let safe_char = function 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '_' | '-' | '.' -> true | _ -> false

(* [s] as a service argument: other characters become '_' (liteqube's dom0
   handlers show '_' as a space), runs of '_' one, at most [max] long. *)
let clean ~max s =
  let b = Buffer.create (String.length s) in
  String.iter
    (fun c ->
      let c = if safe_char c then c else '_' in
      let n = Buffer.length b in
      if not (c = '_' && n > 0 && Buffer.nth b (n - 1) = '_') then Buffer.add_char b c)
    s;
  let s = Buffer.contents b in
  if String.length s > max then String.sub s 0 max else s

(* dom0's popup for a failure, which names this qube, has room for this much
   of the reason: qrexec takes a service name with its argument of up to 63
   characters. The rest is in liteqube.NetStatus and on the console. *)
let error_service why =
  let service = "liteqube.Error+" in
  service ^ clean ~max:(63 - String.length service) why

(* What can be the reason, with the words that tell one from another first. *)
let bad_options why = "bad kernelopts: " ^ why
let no_uplink e = "no uplink: " ^ (match e with Failure why -> why | e -> Printexc.to_string e)

(* A network name as given (--net-name): it must be a valid argument as it
   is, so that it always names the same Tor state. fw-tor keeps that in a
   directory of this name. *)
let valid_name s =
  String.length s > 0 && String.length s <= 31 && String.for_all safe_char s && s <> "." && s <> ".."

(* A qube name (--tor-qube), as Qubes allows them. *)
let valid_qube s =
  String.length s > 0
  && String.length s <= 31
  && (match s.[0] with 'A' .. 'Z' | 'a' .. 'z' -> true | _ -> false)
  && String.for_all safe_char s

type t = {
  config : config;
  send : vm:string -> service:string -> result Lwt.t;
  sleep : int64 -> unit Lwt.t;
  now : unit -> int64;
  mutable link : bool;
  mutable bound : bool;
  mutable gen : int;  (* bumped by every change of [state t] *)
  mutable stable : bool;  (* [state t] has held [debounce] *)
  mutable grace_over : bool;
  mutable sent : state option;  (* the state announced last *)
  mutable resend : bool;  (* dom0 asked for the state again *)
  mutable failure : string option;  (* to report, see [failed] *)
  mutable busy : bool;  (* a [flush] is running *)
  mutable again : bool;  (* and another was asked for meanwhile *)
  mutable credit : int64;  (* time worth of tokens, at most [burst] * [refill] *)
  mutable credit_at : int64;
  mutable signal_ok : bool;
  mutable error_ok : bool;
  mutable tor_refused : int;
  mutable ap_wanted : bool;  (* a liteqube.WifiRequestAP waits for its answer *)
  mutable last_ap : int64 option;  (* when one was answered last *)
  mutable calls : int;
  mutable failures : int;
}

let state t = if not t.link then Disconnected else if t.bound then Connected else Connecting

let call t ~vm ~service ~on_denied =
  t.calls <- t.calls + 1;
  let timeout =
    let* () = t.sleep t.config.call_timeout in
    Lwt.return (`Error "timed out")
  in
  let* r =
    Lwt.catch
      (fun () -> Lwt.choose [ t.send ~vm ~service; timeout ])
      (fun e -> Lwt.return (`Error (Printexc.to_string e)))
  in
  (match r with
   | `Ok -> ()
   | `Denied -> on_denied ()
   | `Error e ->
       t.failures <- t.failures + 1;
       Log.warn (fun m -> m "%s %s: %s" vm service e));
  Lwt.return_unit

(* A dom0 service that refused us: not called again (see the top). *)
let dom0_refused service off () =
  Log.warn (fun m -> m "dom0 refused %s (no qrexec policy for this qube?): not calling it again" service);
  off ()

let signal t code =
  if not t.signal_ok then Lwt.return_unit
  else
    call t ~vm:"dom0" ~service:("liteqube.SignalWifi+" ^ code)
      ~on_denied:(dom0_refused "liteqube.SignalWifi" (fun () -> t.signal_ok <- false))

(* Not switched off by a refusal, unlike the dom0 services (see the top). *)
let tor_set_ap t =
  match t.config.tor with
  | Some vm ->
      call t ~vm ~service:("liteqube.TorSetAP+" ^ t.config.name) ~on_denied:(fun () ->
          t.tor_refused <- t.tor_refused + 1;
          Log.info (fun m ->
              m "%s refused liteqube.TorSetAP (not running? sent again with the next connection)" vm))
  | None -> Lwt.return_unit

(* What core-net sends for each state, in its order; [tor]: the Tor qube
   too, as on a change (liteqube.WifiMonitor's answer leaves it out). That
   TorSetAP answers a pending liteqube.WifiRequestAP as well. *)
let announce t ~tor = function
  | Disconnected ->
      let* () = signal t "ST-0" in
      let* () = signal t "AP-" in
      signal t "LN-0"
  | Connecting ->
      let* () = signal t "ST-30" in
      signal t "LN-0"
  | Connected ->
      let* () = signal t "LN-1" in
      let* () = signal t ("AP-" ^ t.config.name) in
      let* () = signal t "ST-100" in
      if tor then begin
        (* an answer to a waiting request counts for [ap_interval] *)
        if t.ap_wanted then t.last_ap <- Some (t.now ());
        t.ap_wanted <- false;
        tor_set_ap t
      end
      else Lwt.return_unit

(* A token now, or how long until there is one. *)
let take_token t =
  let now = t.now () in
  let cap = Int64.mul (Int64.of_int t.config.burst) t.config.refill in
  let c = Int64.add t.credit (Int64.sub now t.credit_at) in
  t.credit <- (if Int64.compare c cap > 0 then cap else c);
  t.credit_at <- now;
  if Int64.compare t.credit t.config.refill >= 0 then begin
    t.credit <- Int64.sub t.credit t.config.refill;
    `Go
  end
  else `Wait (Int64.sub t.config.refill t.credit)

(* May the current state [s], new, go out now? *)
let ready t s = t.stable && (s = Connected || t.sent <> None || t.grace_over)

(* Send what is due, one call at a time; a call that finds one running
   leaves it to look again. *)
let rec flush t =
  if t.busy then begin
    t.again <- true;
    Lwt.return_unit
  end
  else begin
    t.busy <- true;
    t.again <- false;
    Lwt.finalize
      (fun () -> drain t)
      (fun () ->
        t.busy <- false;
        if t.again then Lwt.async (fun () -> flush t);
        Lwt.return_unit)
  end

and drain t =
  let with_token f =
    match take_token t with
    | `Wait w ->
        let* () = t.sleep w in
        drain t
    | `Go ->
        let* () = f () in
        drain t
  in
  match t.failure with
  | Some why ->
      with_token (fun () ->
          t.failure <- None;
          t.sent <- Some Disconnected;
          t.resend <- false;
          let* () = announce t ~tor:false Disconnected in
          if t.error_ok then
            call t ~vm:"dom0" ~service:(error_service why)
              ~on_denied:(dom0_refused "liteqube.Error" (fun () -> t.error_ok <- false))
          else Lwt.return_unit)
  | None ->
      let s = state t in
      let fresh = t.sent <> Some s in
      if fresh && ready t s then
        with_token (fun () ->
            t.sent <- Some s;
            t.resend <- false;
            Log.info (fun m -> m "notifying: %s" (state_name s));
            announce t ~tor:true s)
      else if (not fresh) && t.resend then
        with_token (fun () ->
            t.resend <- false;
            announce t ~tor:false s)
      else if (not fresh) && s = Connected && t.ap_wanted then begin
        (* the Tor qube asked, and "connected" is still what it was told:
           no token, request_ap limits these *)
        t.ap_wanted <- false;
        t.last_ap <- Some (t.now ());
        let* () = tor_set_ap t in
        drain t
      end
      else Lwt.return_unit (* nothing new, or not yet: a timer flushes *)

(* [state t] changed: it is stable once it has held [debounce]. *)
let changed t =
  t.gen <- t.gen + 1;
  t.stable <- false;
  let g = t.gen in
  Lwt.async (fun () ->
      let* () = t.sleep t.config.debounce in
      if t.gen = g then begin
        t.stable <- true;
        flush t
      end
      else Lwt.return_unit)

let update t f =
  let before = state t in
  f ();
  if state t <> before then changed t

(* The driver's link hook and DHCP's bound hook. *)
let set_link t up = update t (fun () -> t.link <- up)
let set_bound t b = update t (fun () -> t.bound <- b)

let real_sleep ns = Mirage_sleep.ns ns
let real_now () = Mirage_mtime.elapsed_ns ()

let create ?(sleep = real_sleep) ?(now = real_now) ?(config = default_config) ~send ~link ~bound () =
  let t0 = now () in
  let t =
    {
      config; send; sleep; now; link; bound; gen = 0; stable = false; grace_over = false; sent = None;
      resend = false; failure = None; busy = false; again = false;
      credit = Int64.mul (Int64.of_int config.burst) config.refill; credit_at = t0;
      signal_ok = true; error_ok = true; tor_refused = 0; ap_wanted = false; last_ap = None; calls = 0;
      failures = 0;
    }
  in
  changed t;
  Lwt.async (fun () ->
      let* () = sleep config.boot_grace in
      t.grace_over <- true;
      flush t);
  t

(* dom0 asks again (liteqube.WifiMonitor): the state once more, without
   liteqube.TorSetAP, as core-net's liteqube.WifiMonitor does. *)
let refresh t =
  t.resend <- true;
  Lwt.async (fun () -> flush t)

(* dom0 asks for the network's name to be sent to the Tor qube
   (liteqube.WifiRequestAP; core-net-u takes no call from another qube, so
   not the Tor qube's own at its boot): answered with TorSetAP as soon as
   "connected" has been announced
   and still holds (after a glitch, once the state has held [debounce]
   again), or by the next "connected" announcement. A request within
   [ap_interval] of the last one answered is dropped. *)
let request_ap t =
  match t.config.tor with
  | None -> Log.info (fun m -> m "liteqube.WifiRequestAP: no Tor qube (no --net-name, or --tor-qube empty)")
  | Some _ ->
      let due =
        match t.last_ap with None -> true | Some l -> Int64.compare (Int64.sub (t.now ()) l) t.config.ap_interval >= 0
      in
      if due && not t.ap_wanted then begin
        t.ap_wanted <- true;
        Lwt.async (fun () -> flush t)
      end

(* The uplink could not be brought up: report disconnected, and why. *)
let failed t why =
  t.failure <- Some why;
  Lwt.async (fun () -> flush t)

let pp_status ppf t =
  let refused =
    List.filter_map
      (fun (ok, s) -> if ok then None else Some s)
      [ (t.signal_ok, "SignalWifi"); (t.error_ok, "Error") ]
  in
  Fmt.pf ppf "notify=%s calls=%d failed=%d%s%s"
    (match t.sent with None -> "none" | Some s -> state_name s)
    t.calls t.failures
    (match refused with [] -> "" | l -> " refused=" ^ String.concat "," l)
    (match t.config.tor with
     | None -> " torsetap=off"
     | Some _ -> if t.tor_refused = 0 then "" else Fmt.str " torsetap_refused=%d" t.tor_refused)
