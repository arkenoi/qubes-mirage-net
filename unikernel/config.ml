(* mirage >= 4.9.0 & < 4.11.0 *)
(* qubes-mirage-net: liteqube's core-net (the netvm holding the physical
   NIC) as a MirageOS unikernel for Xen. EXPERIMENTAL.

   Package list from qubes-mirage-firewall 0.9.5's config.ml (Copyright (C)
   2017, Thomas Leonard <thomas.leonard@unikernel.com>; BSD-2, see
   LICENSE.qubes-mirage-firewall.md), plus what the igc driver (../igc) and
   the router (../netcore) need. Makefile.user adds those two local
   libraries, symlinked here, to the generated dune stanza.

   Build: see README.md, section Build. The .xen image boots in an HVM qube through ../hvmboot (PCI passthrough needs HVM;
   solo5-xen is a PVH image), see README.md. *)
open Mirage

let main =
  main
    ~packages:
      [
        package "vchan" ~min:"4.0.2";
        package "cstruct";
        package "tcpip" ~min:"9.0.0" ~sublibs:[ "ipv4"; "tcp"; "udp"; "icmpv4" ];
        package ~min:"2.3.0" ~sublibs:[ "mirage" ] "arp";
        package ~min:"3.0.0" "ethernet";
        package "shared-memory-ring" ~min:"3.0.0";
        (* 2.1.9 (and the mirage-xen 9.0.1 it needs, for grant copies) is
           newer than the opam-repository commit the toolchain pins: pinned
           here, to the release tags' commits, so that make lock takes them
           without moving that pin *)
        package "mirage-net-xen" ~min:"2.1.9" ~pin_version:"2.1.9"
          ~pin:"git+https://github.com/mirage/mirage-net-xen.git#03d7ac1065c395f7a0e351ac5e2e0a64a0562d1c";
        package "ipaddr" ~min:"5.2.0";
        package "macaddr";
        package "mirage-net";
        (* < 2.1.0: qrexec_agent.ml is 2.0.0's agent and uses its
           Formats (2.1.0 dropped qrexec V3) *)
        package "mirage-qubes" ~min:"0.9.1" ~max:"2.1.0";
        package ~min:"3.0.1" "mirage-nat";
        package "mirage-logs";
        package "mirage-xen" ~min:"9.0.1" ~pin_version:"9.0.1"
          ~pin:"git+https://github.com/mirage/mirage-xen.git#b2590f51d43dff8fc67c4f7355b270071857e619";
        package ~min:"6.4.0" "dns-client";
        package "dns";
        package "pf-qubes";
        package ~min:"2.1.0" "charrua";
        package ~min:"2.1.0" "charrua-client";
        package "mirage-crypto-rng";
        package "mirage-mtime";
        package "mirage-sleep";
        package "duration";
      ]
    "Unikernel" job

let () = register "qubes-net" [ main ]
