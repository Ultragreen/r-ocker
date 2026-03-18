# lib/container.rb
require "fileutils"
require_relative "container_fs"
require_relative "cgroup_manager"
require_relative "network_manager"

module Rocker
  module Implementations  
    class Container
      include Rocker::Helpers
    attr_reader :id, :name, :image, :image_path, :command, :error, :pid, :limits, :network
    
    def initialize(id:, name:, image:, image_path:, command:,
                   limits:, network:, volumes:, env:, debug: false)
      @id         = id
      @name       = name
      @image      = image
      @image_path = image_path
      @command    = command
      @limits     = limits
      @network    = network
      @volumes    = volumes
      @env        = env
      @debug      = debug
      @run_dir    = "/tmp/r-ocker/runs/#{@id}"
      @fs         = ContainerFS.new(@id, @image_path, @run_dir, @volumes)
      @cgroups    = CgroupManager.new(@id, @limits)
      @net        = NetworkManager.new(@id) if @network
      @pid        = nil
      register_container(self)
    end
    
    def run
      log "Préparation du filesystem..."
      @fs.setup
      
      log "Configuration des cgroups..."
      @cgroups.setup
      
      log "Démarrage du container..."
      @pid = spawn_container
      
      log "Cgroup : ajout PID #{@pid}..."
      @cgroups.add_process(@pid)
      
      if @network
        log "Configuration réseau..."
        @net.setup(@pid)
      end
      update_container id: self.id, status: 'running', pid: @pid
      log "Container prêt (PID #{@pid})\n"
      puts  "─" * 50
      Process.wait(@pid)
      puts "─" * 50
    ensure
      teardown
    end
    
    private
    
    def spawn_container
      init_script = build_init_script
      
      unshare_flags = %w[
      --uts
      --pid         
      --fork        
      --mount       
      --ipc         
    ] 
      unshare_flags << "--net" if @network
      unshare_flags << "--mount-proc"
      
      full_cmd = [
        "unshare", *unshare_flags,
        "chroot", @fs.rootfs,
        "/bin/sh", "-c", init_script
      ].join(" ")
      
      log "CMD: #{full_cmd}" if @debug
      
      pid = spawn(full_cmd)
      pid
    end
    
    def build_init_script
      env_exports = @env.map { |e| "export #{e[:key]}=#{e[:value]}" }.join("\n")
      
      <<~SCRIPT
      "hostname #{@name}
      mount -t proc proc /proc
      #{env_exports}
      export PS1='#{@name} # '
      export HOME=/root
      export TERM=xterm
      export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
      cd /root
      #{@command.join(" ")}"
      SCRIPT
    end

    def teardown
      log "Teardown..."
      @net&.cleanup
      @cgroups.cleanup
      @fs.cleanup
      update_container id: self.id, status: 'stopped'
    end
    
    def log(msg)
      puts "  [container] #{msg}".colorize(:light_black) if @debug || msg.include?("prêt")
    end
  end
end
end
