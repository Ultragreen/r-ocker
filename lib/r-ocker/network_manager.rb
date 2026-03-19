module Rocker
  module Implementations
  class NetworkManager
    # Containers dedicated subnets
    # IP in 10.200.0.0/24 for each container
    BRIDGE_NAME    = "br-containers"
    BRIDGE_IP      = "10.200.0.1"
    SUBNET         = "10.200.0.0/24"
    CONTAINER_BASE = "10.200.0"
    
    def initialize(id)
      @id         = id[0..7]
      @veth_host  = "veth_h_#{@id}"  # Host interface
      @veth_guest = "veth_g_#{@id}"  # Container interface
      @container_ip = assign_ip
    end
    
    # ─────────────────────────────────────────────
    #  Full network Setup
    #  call after process spawn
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
    #  Bridge Linux shared against all containers
    #
    #  host
    #  └── br-containers (10.200.0.1)
    #      ├── veth_h_abc123  ←→  veth_g_abc123 (in ns container A)
    #      └── veth_h_def456  ←→  veth_g_def456 (in ns container B)
    # ─────────────────────────────────────────────
    def ensure_bridge
      unless bridge_exists?
        run_cmd "ip link add #{BRIDGE_NAME} type bridge"
        run_cmd "ip addr add #{BRIDGE_IP}/24 dev #{BRIDGE_NAME}"
        run_cmd "ip link set #{BRIDGE_NAME} up"
      end
    end
    
    # ─────────────────────────────────────────────
    #  veth pair (virtual ethernet)
    #
    #  Network pipe againts 2 namespaces
    #  input veth_host to veth_guest
    # ─────────────────────────────────────────────
    def create_veth_pair
      run_cmd "ip link add #{@veth_host} type veth peer name #{@veth_guest}"
      run_cmd "ip link set #{@veth_host} up"
    end
    
    def attach_veth_to_bridge
      run_cmd "ip link set #{@veth_host} master #{BRIDGE_NAME}"
    end
    
    # ─────────────────────────────────────────────
    #  Move guest interface in the namesapce namespace
    #  Container Network ( identified by its PID)
    # ─────────────────────────────────────────────
    def move_veth_to_container_ns
      run_cmd "ip link set #{@veth_guest} netns #{@pid}"
    end
    
    # ─────────────────────────────────────────────
    #  Network config in container
    #  via nsenter 
    # ─────────────────────────────────────────────
    def configure_container_network
      ns_cmd = "nsenter --target #{@pid} --net --"
      
      # Renaming : interface => eth0 (standard)
      run_cmd "#{ns_cmd} ip link set #{@veth_guest} name eth0"
      
      # Assign IP
      run_cmd "#{ns_cmd} ip addr add #{@container_ip}/24 dev eth0"
      
      # Activate interface
      run_cmd "#{ns_cmd} ip link set eth0 up"
      run_cmd "#{ns_cmd} ip link set lo up"
      
      # Default route to bridge (gateway)
      run_cmd "#{ns_cmd} ip route add default via #{BRIDGE_IP}"
    end
    
    # ─────────────────────────────────────────────
    #  NAT via iptables for internet access
    #
    #  Container → bridge → iptables MASQUERADE → internet
    # ─────────────────────────────────────────────
    def setup_nat
      # Host IP forwarding IP
      File.write("/proc/sys/net/ipv4/ip_forward", "1")
      
      # MASQUERADE 
      run_cmd(
        "iptables -t nat -A POSTROUTING " \
        "-s #{SUBNET} ! -o #{BRIDGE_NAME} " \
        "-j MASQUERADE 2>/dev/null || true"
      )
      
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
      slaves = `ls /sys/class/net/#{BRIDGE_NAME}/brif 2>/dev/null`.split
      if slaves.empty?
        system("ip link set #{BRIDGE_NAME} down 2>/dev/null")
        system("ip link del #{BRIDGE_NAME} 2>/dev/null")
      end
    end
    
    # ─────────────────────────────────────────────
    #  IP simple Assignation
    #  10.200.0.2 → 10.200.0.254
    #  Based on hash container id
    # ─────────────────────────────────────────────
    def assign_ip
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
