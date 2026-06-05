use anyhow::{bail, Result};
use std::net::{Ipv4Addr, Ipv6Addr};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

// SOCKS5 constants
const SOCKS5_VERSION: u8 = 0x05;
const AUTH_NO_AUTH: u8 = 0x00;
const CMD_CONNECT: u8 = 0x01;
const ATYP_IPV4: u8 = 0x01;
const ATYP_DOMAIN: u8 = 0x03;
const ATYP_IPV6: u8 = 0x04;
const REP_SUCCESS: u8 = 0x00;
const REP_FAILURE: u8 = 0x01;
const REP_CMD_UNSUPPORTED: u8 = 0x07;
const REP_ATYP_UNSUPPORTED: u8 = 0x08;

#[tokio::main]
async fn main() -> Result<()> {
    let bind_addr = std::env::args()
        .nth(1)
        .unwrap_or_else(|| "0.0.0.0:1080".to_string());

    let listener = TcpListener::bind(&bind_addr).await?;
    eprintln!("[usb-proxy] listening on {bind_addr}");

    loop {
        let (stream, peer) = listener.accept().await?;
        tokio::spawn(async move {
            if let Err(e) = handle_client(stream).await {
                eprintln!("[{peer}] {e}");
            }
        });
    }
}

async fn handle_client(mut client: TcpStream) -> Result<()> {
    client.set_nodelay(true)?;

    // --- Greeting ---
    let mut ver_nmethods = [0u8; 2];
    client.read_exact(&mut ver_nmethods).await?;

    if ver_nmethods[0] != SOCKS5_VERSION {
        bail!("not SOCKS5 (got version {:02x})", ver_nmethods[0]);
    }

    let nmethods = ver_nmethods[1] as usize;
    let mut _methods = vec![0u8; nmethods];
    client.read_exact(&mut _methods).await?;

    // Always respond: no authentication required
    client.write_all(&[SOCKS5_VERSION, AUTH_NO_AUTH]).await?;

    // --- Request ---
    let mut req_header = [0u8; 4];
    client.read_exact(&mut req_header).await?;

    if req_header[0] != SOCKS5_VERSION {
        bail!("bad SOCKS5 request version");
    }

    if req_header[1] != CMD_CONNECT {
        socks5_reply(&mut client, REP_CMD_UNSUPPORTED).await?;
        bail!("unsupported command: {:02x}", req_header[1]);
    }

    // req_header[2] is reserved
    let target = match req_header[3] {
        ATYP_IPV4 => {
            let mut octets = [0u8; 4];
            client.read_exact(&mut octets).await?;
            let port = client.read_u16().await?;
            format!("{}:{}", Ipv4Addr::from(octets), port)
        }
        ATYP_DOMAIN => {
            let len = client.read_u8().await? as usize;
            let mut name = vec![0u8; len];
            client.read_exact(&mut name).await?;
            let port = client.read_u16().await?;
            let name = String::from_utf8(name)?;
            format!("{name}:{port}")
        }
        ATYP_IPV6 => {
            let mut octets = [0u8; 16];
            client.read_exact(&mut octets).await?;
            let port = client.read_u16().await?;
            format!("[{}]:{}", Ipv6Addr::from(octets), port)
        }
        t => {
            socks5_reply(&mut client, REP_ATYP_UNSUPPORTED).await?;
            bail!("unsupported address type: {:02x}", t);
        }
    };

    // --- Connect upstream ---
    let upstream = match TcpStream::connect(&target).await {
        Ok(s) => s,
        Err(e) => {
            socks5_reply(&mut client, REP_FAILURE).await?;
            bail!("connect to {target} failed: {e}");
        }
    };

    upstream.set_nodelay(true)?;
    eprintln!("[+] → {target}");

    socks5_reply(&mut client, REP_SUCCESS).await?;

    // --- Relay ---
    let (mut cr, mut cw) = client.into_split();
    let (mut ur, mut uw) = upstream.into_split();

    let c2u = tokio::io::copy(&mut cr, &mut uw);
    let u2c = tokio::io::copy(&mut ur, &mut cw);

    tokio::select! {
        r = c2u => { if let Err(e) = r { eprintln!("c→u: {e}"); } }
        r = u2c => { if let Err(e) = r { eprintln!("u→c: {e}"); } }
    }

    Ok(())
}

/// Send a minimal SOCKS5 reply (IPv4 bind addr 0.0.0.0:0)
async fn socks5_reply(client: &mut TcpStream, rep: u8) -> Result<()> {
    client
        .write_all(&[SOCKS5_VERSION, rep, 0x00, ATYP_IPV4, 0, 0, 0, 0, 0, 0])
        .await?;
    Ok(())
}
