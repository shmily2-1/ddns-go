package main

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/jeessy2/ddns-go/v6/config"
	"github.com/jeessy2/ddns-go/v6/util"
	"gopkg.in/yaml.v3"
)

const managedMarker = "# Managed by ddns-go install.sh (shmily2-1/ddns-go)\n"
const managedIPv4URL = "https://ipv4.icanhazip.com"

func loadManagedConfig(path string) (config.Config, error) {
	conf := config.Config{NotAllowWanAccess: true}
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return conf, nil
	}
	if err != nil {
		return conf, err
	}
	if !strings.HasPrefix(string(data), managedMarker) {
		return conf, errors.New("configuration is not managed by ddns")
	}
	return conf, yaml.Unmarshal(data, &conf)
}

func saveManagedConfig(path string, conf config.Config) error {
	data, err := yaml.Marshal(conf)
	if err != nil {
		return err
	}
	file, err := os.CreateTemp(filepath.Dir(path), ".ddns-config-")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	_, writeErr := file.Write(append([]byte(managedMarker), data...))
	if err := errors.Join(writeErr, file.Close()); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}

func applyManagedDNS(conf *config.Config, fields []string) error {
	if len(fields) < 1 {
		return errors.New("missing Cloudflare settings")
	}
	if len(conf.DnsConf) == 0 {
		conf.DnsConf = append(conf.DnsConf, config.DnsConfig{Name: "Cloudflare", TTL: "1", DNS: config.DNS{Name: "cloudflare"}})
	}
	entry := &conf.DnsConf[0]
	if entry.DNS.Name != "cloudflare" {
		return errors.New("the managed DNS provider must be Cloudflare")
	}
	if fields[0] != "" {
		entry.DNS.Secret = fields[0]
	}
	if len(fields) > 1 {
		entry.Ipv4.Domains = fields[1:]
	}
	if entry.DNS.Secret == "" || len(entry.Ipv4.Domains) == 0 {
		return errors.New("Cloudflare API Token and IPv4 domains are required")
	}
	entry.Ipv4.Enable = true
	entry.Ipv4.GetType = "url"
	entry.Ipv4.URL = managedIPv4URL
	entry.Ipv6.Enable = false
	return nil
}

func setManagedWebAccount(conf *config.Config, fields []string) error {
	if len(fields) != 2 || strings.TrimSpace(fields[0]) == "" || len(fields[1]) < 12 {
		return errors.New("username and a password of at least 12 bytes are required")
	}
	conf.NotAllowWanAccess = false
	hash, err := conf.CheckPassword(fields[1])
	if err != nil {
		return err
	}
	conf.Username, conf.Password = strings.TrimSpace(fields[0]), hash
	return nil
}

func readManagedFields() ([]string, error) {
	var fields []string
	scanner := bufio.NewScanner(os.Stdin)
	for scanner.Scan() {
		fields = append(fields, scanner.Text())
	}
	return fields, scanner.Err()
}

func manageConfig(path, action string) error {
	conf, err := loadManagedConfig(path)
	if err != nil {
		return err
	}
	if action == "web-state" {
		if !conf.NotAllowWanAccess && conf.Username != "" && util.IsHashedPassword(conf.Password) {
			fmt.Println("public")
		} else {
			fmt.Println("off")
		}
		return nil
	}
	fields, err := readManagedFields()
	if err != nil {
		return err
	}
	switch action {
	case "apply":
		err = applyManagedDNS(&conf, fields)
	case "web-enable":
		err = setManagedWebAccount(&conf, fields)
	case "web-disable":
		conf.NotAllowWanAccess = true
	default:
		return fmt.Errorf("unknown config action %q", action)
	}
	if err != nil {
		return err
	}
	return saveManagedConfig(path, conf)
}
