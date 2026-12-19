package cmd

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"time"

	"github.com/iamveen/devpod-proxmox-provider/pkg/options"
	"github.com/iamveen/devpod-proxmox-provider/pkg/proxmox"
	"github.com/spf13/cobra"
	"golang.org/x/crypto/ssh"
)

const workspaceSSHUser = "devpod"

// commandCmd runs $COMMAND on the workspace VM over SSH, wiring stdin/stdout/stderr
// through and returning the remote exit status. DevPod uses it to inject its agent
// and tunnel the workspace SSH server.
var commandCmd = &cobra.Command{
	Use:   "command",
	Short: "Run $COMMAND on the workspace VM over SSH",
	RunE:  runCommand,
}

func init() {
	RootCmd.AddCommand(commandCmd)
}

func runCommand(cmd *cobra.Command, args []string) error {
	ctx := cmd.Context()
	opts := options.FromEnv()
	if err := opts.Validate(); err != nil {
		return err
	}
	command := os.Getenv("COMMAND")
	if command == "" {
		return fmt.Errorf("COMMAND not set")
	}
	if opts.MachineFolder == "" {
		return fmt.Errorf("MACHINE_FOLDER not set")
	}

	signer, err := loadSigner(filepath.Join(opts.MachineFolder, "id_ed25519"))
	if err != nil {
		return err
	}

	vmid, err := findVMByMachineID(ctx, opts)
	if err != nil {
		return err
	}
	client := proxmox.NewHTTPClient(opts.Host, opts.Port, opts.Token)
	ip, err := proxmox.WaitForIP(ctx, client, opts.Node, vmid, 2*time.Minute)
	if err != nil {
		return fmt.Errorf("waiting for IP: %w", err)
	}

	conn, err := dialSSH(ctx, net.JoinHostPort(ip, "22"), signer, hostKeyCallback(filepath.Join(opts.MachineFolder, "ssh_host_key")), 2*time.Minute)
	if err != nil {
		return err
	}
	defer conn.Close()

	sess, err := conn.NewSession()
	if err != nil {
		return fmt.Errorf("opening SSH session: %w", err)
	}
	defer sess.Close()
	sess.Stdin = cmd.InOrStdin()
	sess.Stdout = cmd.OutOrStdout()
	sess.Stderr = cmd.ErrOrStderr()

	if err := sess.Run(command); err != nil {
		var exitErr *ssh.ExitError
		if errors.As(err, &exitErr) {
			conn.Close()
			os.Exit(exitErr.ExitStatus())
		}
		return err
	}
	return nil
}

func loadSigner(path string) (ssh.Signer, error) {
	pem, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("reading SSH private key: %w", err)
	}
	signer, err := ssh.ParsePrivateKey(pem)
	if err != nil {
		return nil, fmt.Errorf("parsing SSH private key: %w", err)
	}
	return signer, nil
}

// dialSSH retries until sshd on a freshly booted VM accepts the key or timeout elapses.
func dialSSH(ctx context.Context, addr string, signer ssh.Signer, hk ssh.HostKeyCallback, timeout time.Duration) (*ssh.Client, error) {
	cfg := &ssh.ClientConfig{
		User:            workspaceSSHUser,
		Auth:            []ssh.AuthMethod{ssh.PublicKeys(signer)},
		HostKeyCallback: hk,
		Timeout:         10 * time.Second,
	}
	deadline := time.Now().Add(timeout)
	var lastErr error
	for {
		c, err := ssh.Dial("tcp", addr, cfg)
		if err == nil {
			return c, nil
		}
		lastErr = err
		if time.Now().After(deadline) {
			return nil, fmt.Errorf("SSH to %s: %w", addr, lastErr)
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(3 * time.Second):
		}
	}
}

// hostKeyCallback implements trust-on-first-use: the first host key seen is stored in
// path; later connections must present the same key.
func hostKeyCallback(path string) ssh.HostKeyCallback {
	return func(_ string, _ net.Addr, key ssh.PublicKey) error {
		got := ssh.MarshalAuthorizedKey(key)
		known, err := os.ReadFile(path)
		if errors.Is(err, os.ErrNotExist) {
			return os.WriteFile(path, got, 0o600)
		}
		if err != nil {
			return err
		}
		if !bytes.Equal(bytes.TrimSpace(known), bytes.TrimSpace(got)) {
			return fmt.Errorf("SSH host key changed (pinned in %s); delete the file if the VM was rebuilt", path)
		}
		return nil
	}
}
