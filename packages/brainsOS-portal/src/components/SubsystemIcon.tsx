import React from 'react';
import {
  Terminal,
  Mail,
  GitBranch,
  Shield,
  Network,
  Activity,
  Cpu,
  Users,
  HelpCircle,
  KeyRound,
} from 'lucide-react';

interface SubsystemIconProps {
  id: string;
  color?: string;
  className?: string;
}

/**
 * Shared icon resolver for subsystem cards, the ThinSpine rail, and ViewportFrame header.
 *
 * Matches both canonical subsystem IDs (`mail`, `gateway`, `egress`, `secrets`, `telemetry`,
 * `auth`, `editor`) and legacy aliases (`comms`, `security`, `network`, `vault`, `trace`,
 * `users`, `console`) so older bookmarks or URL hashes still render the expected icon.
 */
export const SubsystemIcon: React.FC<SubsystemIconProps> = ({
  id,
  color,
  className = 'w-5 h-5',
}) => {
  const style = color ? { color } : undefined;
  switch (id) {
    case 'editor':
    case 'console':
      return <Terminal className={className} style={style} />;
    case 'mail':
    case 'comms':
      return <Mail className={className} style={style} />;
    case 'git':
      return <GitBranch className={className} style={style} />;
    case 'gateway':
    case 'security':
      return <Shield className={className} style={style} />;
    case 'egress':
    case 'network':
      return <Network className={className} style={style} />;
    case 'secrets':
    case 'vault':
      return <KeyRound className={className} style={style} />;
    case 'telemetry':
    case 'trace':
      return <Activity className={className} style={style} />;
    case 'system':
      return <Cpu className={className} style={style} />;
    case 'auth':
    case 'users':
      return <Users className={className} style={style} />;
    case 'help':
      return <HelpCircle className={className} style={style} />;
    default:
      return <Terminal className={className} style={style} />;
  }
};
