(* New for qubes-mirage-net's native GRO test (scripts/test-gro.sh): as much
   of netcore/fw_utils.ml as netcore/gro.ml uses, without its dependency on
   Qubes' firewall rules. *)
class type client_link = object
  method mtu : int
  method max_ipv4 : int
  method write_ipv4 : gso_size:int -> int -> (Cstruct.t -> int) -> unit Lwt.t
end

let level_for _ = Logs.Warning
