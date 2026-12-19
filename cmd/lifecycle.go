package cmd

import (
	"context"
	"fmt"
	"time"

	"github.com/iamveen/devpod-proxmox-provider/pkg/options"
	"github.com/iamveen/devpod-proxmox-provider/pkg/proxmox"
	"github.com/spf13/cobra"
)

var deleteCmd = &cobra.Command{
	Use:   "delete",
	Short: "Delete a workspace VM",
	RunE:  runDelete,
}

func init() {
	RootCmd.AddCommand(deleteCmd)
}

func runDelete(cmd *cobra.Command, args []string) error {
	ctx := cmd.Context()
	opts := options.FromEnv()
	if err := opts.Validate(); err != nil {
		return err
	}

	client := proxmox.NewHTTPClient(opts.Host, opts.Port, opts.Token)

	vmid, err := findVMByMachineID(ctx, opts)
	if err != nil {
		// VM not found — already deleted
		return nil
	}

	// Check current status
	s, err := client.GetVMStatus(ctx, opts.Node, vmid)
	if err != nil {
		// VM already gone
		return nil
	}

	// If running, shut it down first
	if s.Status == "running" {
		fmt.Fprintf(cmd.OutOrStdout(), "Shutting down VM %d...\n", vmid)
		_, _ = client.ShutdownVM(ctx, opts.Node, vmid)
		// ACPI/guest-agent shutdown returns before the VM is off, and Proxmox refuses
		// to destroy a running VM, so wait for "stopped" and force-stop if needed.
		if err := ensureStopped(ctx, client, opts.Node, vmid, 60*time.Second); err != nil {
			return err
		}
	}

	// Destroy the VM
	upid, err := client.DeleteVM(ctx, opts.Node, vmid, true)
	if err != nil {
		return fmt.Errorf("deleting VM: %w", err)
	}
	if err := client.WaitForTask(ctx, opts.Node, upid, 5*time.Minute); err != nil {
		return fmt.Errorf("waiting for delete: %w", err)
	}
	fmt.Fprintf(cmd.OutOrStdout(), "VM %d deleted\n", vmid)
	return nil
}

var startCmd = &cobra.Command{
	Use:   "start",
	Short: "Start a stopped workspace VM",
	RunE:  runStart,
}

func init() {
	RootCmd.AddCommand(startCmd)
}

func runStart(cmd *cobra.Command, args []string) error {
	ctx := cmd.Context()
	opts := options.FromEnv()
	if err := opts.Validate(); err != nil {
		return err
	}

	client := proxmox.NewHTTPClient(opts.Host, opts.Port, opts.Token)

	vmid, err := findVMByMachineID(ctx, opts)
	if err != nil {
		return fmt.Errorf("VM not found: %w", err)
	}

	upid, err := client.StartVM(ctx, opts.Node, vmid)
	if err != nil {
		return fmt.Errorf("starting VM: %w", err)
	}
	if err := client.WaitForTask(ctx, opts.Node, upid, 5*time.Minute); err != nil {
		return fmt.Errorf("waiting for VM start: %w", err)
	}
	return nil
}

var stopCmd = &cobra.Command{
	Use:   "stop",
	Short: "Stop a running workspace VM",
	RunE:  runStop,
}

func init() {
	RootCmd.AddCommand(stopCmd)
}

func runStop(cmd *cobra.Command, args []string) error {
	ctx := cmd.Context()
	opts := options.FromEnv()
	if err := opts.Validate(); err != nil {
		return err
	}

	client := proxmox.NewHTTPClient(opts.Host, opts.Port, opts.Token)

	vmid, err := findVMByMachineID(ctx, opts)
	if err != nil {
		return fmt.Errorf("VM not found: %w", err)
	}

	upid, err := client.ShutdownVM(ctx, opts.Node, vmid)
	if err != nil {
		return fmt.Errorf("shutting down VM: %w", err)
	}
	if err := client.WaitForTask(ctx, opts.Node, upid, 5*time.Minute); err != nil {
		return fmt.Errorf("waiting for VM shutdown: %w", err)
	}
	return nil
}

// ensureStopped waits up to grace for the VM to power off, then force-stops it and
// waits up to grace again.
func ensureStopped(ctx context.Context, client proxmox.Client, node string, vmid int, grace time.Duration) error {
	if waitForStatus(ctx, client, node, vmid, "stopped", grace) {
		return nil
	}
	upid, err := client.StopVM(ctx, node, vmid)
	if err != nil {
		return fmt.Errorf("force-stopping VM %d: %w", vmid, err)
	}
	if err := client.WaitForTask(ctx, node, upid, 2*time.Minute); err != nil {
		return fmt.Errorf("waiting for force stop: %w", err)
	}
	if !waitForStatus(ctx, client, node, vmid, "stopped", grace) {
		return fmt.Errorf("VM %d did not stop", vmid)
	}
	return nil
}

func waitForStatus(ctx context.Context, client proxmox.Client, node string, vmid int, want string, timeout time.Duration) bool {
	deadline := time.Now().Add(timeout)
	for {
		if s, err := client.GetVMStatus(ctx, node, vmid); err == nil && s.Status == want {
			return true
		}
		if time.Now().After(deadline) {
			return false
		}
		select {
		case <-ctx.Done():
			return false
		case <-time.After(500 * time.Millisecond):
		}
	}
}
