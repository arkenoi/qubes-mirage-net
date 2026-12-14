(* mirage >= 4.9.0 & < 4.11.0 *)
(* Test harness for the igc driver (../igc) and the netcore router
   (../netcore) under QEMU's emulated 82576 ("-device igb"), solo5 virtio
   target; runs in an AppVM, no Xen needed. The network device is the
   virtio-net "client link" of --mode=router (unused otherwise, but QEMU must
   provide one). Makefile.user links the local igc and netcore libraries
   into the generated dune stanza. *)
open Mirage

let main =
  main
    ~packages:
      [
        package "cstruct";
        package "ipaddr";
        package "macaddr";
        package "mirage-net";
        package ~min:"3.0.0" "ethernet";
        package ~min:"2.3.0" ~sublibs:[ "mirage" ] "arp";
        package ~min:"9.0.0" "tcpip" ~sublibs:[ "ipv4"; "tcp"; "udp"; "icmpv4" ];
        package ~min:"2.1.0" "charrua";
        package ~min:"2.1.0" "charrua-client";
        package ~min:"3.0.1" "mirage-nat";
        package ~min:"6.4.0" "dns-client";
        package "dns";
        package "pf-qubes";
        package "mirage-crypto-rng";
        package "digestif";
        package "mirage-mtime";
        package "mirage-sleep";
      ]
    "Unikernel.Main" (network @-> job)

let () = register "igc-test" [ main $ default_network ]
