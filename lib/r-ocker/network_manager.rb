module Rocker
  module Implementations
  class NetworkManager
    # Sous-réseau dédié aux containers
    # Chaque container reçoit une IP dans 10.200.0.0/24
    BRIDGE_NAME    = "br-containers"
    BRIDGE_IP      = "10.200.0.1"
    SUBNET         = "10.200.0.0/24"
    CONTAINER_BASE = "10.200.0"
    
    def initialize(id)
      @id         = id[0..7]
      @veth_host  = "veth_h_#{@id}"  # interface côté hôte
      @veth_guest = "veth_g_#{@id}"  # interface côté container
      @container_ip = assign_ip
    end
    
    # ─────────────────────────────────────────────
    #  Setup réseau complet
    #  Appelé APRÈS le spawn (on a besoin du PID)
    # ─────────────────────────────────────────────
    def setup(pid)
      @pid = pid
      
      ensure_bridge
      create_veth_pair
      attach_veth_to_bridge
      move_veth_to_container_ns
      configure_container_network
      setup_nat
    end
    
    def cleanup
      remove_veth
      cleanup_nat
      cleanup_bridge_if_empty
    end
    
    private
    
    # ─────────────────────────────────────────────
    #  Bridge Linux partagé entre tous les containers
    #
    #  hôte
    #  └── br-containers (10.200.0.1)
    #      ├── veth_h_abc123  ←→  veth_g_abc123 (dans ns container A)
    #      └── veth_h_def456  ←→  veth_g_def456 (dans ns container B)
    # ─────────────────────────────────────────────
    def ensure_bridge
      unless bridge_exists?
        run_cmd "ip link add #{BRIDGE_NAME} type bridge"
        run_cmd "ip addr add #{BRIDGE_IP}/24 dev #{BRIDGE_NAME}"
        run_cmd "ip link set #{BRIDGE_NAME} up"
      end
    end
    
    # ─────────────────────────────────────────────
    #  Paire veth (virtual ethernet)
    #
    #  Une paire veth = tuyau réseau entre 2 namespaces
    #  Tout ce qui entre dans veth_host sort de veth_guest
    # ─────────────────────────────────────────────
    def create_veth_pair
      run_cmd "ip link add #{@veth_host} type veth peer name #{@veth_guest}"
      run_cmd "ip link set #{@veth_host} up"
    end
    
    def attach_veth_to_bridge
      run_cmd "ip link set #{@veth_host} master #{BRIDGE_NAME}"
    end
    
    # ─────────────────────────────────────────────
    #  Déplacer l'interface guest dans le namespace
    #  réseau du container (identifié par son PID)
    # ─────────────────────────────────────────────
    def move_veth_to_container_ns
      run_cmd "ip link set #{@veth_guest} netns #{@pid}"
    end
    
    # ─────────────────────────────────────────────
    #  Configurer le réseau DANS le container
    #  via nsenter (on entre dans son namespace réseau)
    # ─────────────────────────────────────────────
    def configure_container_network
      ns_cmd = "nsenter --target #{@pid} --net --"
      
      # Renommer l'interface en eth0 (plus standard)
      run_cmd "#{ns_cmd} ip link set #{@veth_guest} name eth0"
      
      # Assigner l'IP
      run_cmd "#{ns_cmd} ip addr add #{@container_ip}/24 dev eth0"
      
      # Activer l'interface
      run_cmd "#{ns_cmd} ip link set eth0 up"
      run_cmd "#{ns_cmd} ip link set lo up"
      
      # Route par défaut vers le bridge (gateway)
      run_cmd "#{ns_cmd} ip route add default via #{BRIDGE_IP}"
    end
    
    # ─────────────────────────────────────────────
    #  NAT via iptables pour accès internet
    #
    #  Container → bridge → iptables MASQUERADE → internet
    # ─────────────────────────────────────────────
    def setup_nat
      # Activer le forwarding IP sur l'hôte
      File.write("/proc/sys/net/ipv4/ip_forward", "1")
      
      # MASQUERADE : remplace l'IP source container par l'IP hôte
      run_cmd(
        "iptables -t nat -A POSTROUTING " \
        "-s #{SUBNET} ! -o #{BRIDGE_NAME} " \
        "-j MASQUERADE 2>/dev/null || true"
      )
      
      # Autoriser le forwarding depuis le bridge
      run_cmd(
        "iptables -A FORWARD " \
        "-i #{BRIDGE_NAME} -j ACCEPT 2>/dev/null || true"
      )
      
      run_cmd(
        "iptables -A FORWARD " \
        "-o #{BRIDGE_NAME} -j ACCEPT 2>/dev/null || true"
      )
    end
    
    def remove_veth
      system("ip link del #{@veth_host} 2>/dev/null")
    end
    
    def cleanup_nat
      system(
        "iptables -t nat -D POSTROUTING " \
        "-s #{SUBNET} ! -o #{BRIDGE_NAME} " \
        "-j MASQUERADE 2>/dev/null"
      )
    end
    
    def cleanup_bridge_if_empty
      # Supprimer le bridge seulement s'il n'a plus d'interfaces
      slaves = `ls /sys/class/net/#{BRIDGE_NAME}/brif 2>/dev/null`.split
      if slaves.empty?
        system("ip link set #{BRIDGE_NAME} down 2>/dev/null")
        system("ip link del #{BRIDGE_NAME} 2>/dev/null")
      end
    end
    
    # ─────────────────────────────────────────────
    #  Assignation d'IP simple
    #  10.200.0.2 → 10.200.0.254
    #  Basé sur un hash de l'ID du container
    # ─────────────────────────────────────────────
    def assign_ip
      # Hash déterministe de l'ID → octet entre 2 et 254
      octet = (@id.bytes.sum % 253) + 2
      "#{CONTAINER_BASE}.#{octet}"
    end
    
    def bridge_exists?
      File.exist?("/sys/class/net/#{BRIDGE_NAME}")
    end
    
    def run_cmd(cmd)
      unless system(cmd)
        raise "Commande réseau échouée: #{cmd}"
      end
    end
  end
end
end
