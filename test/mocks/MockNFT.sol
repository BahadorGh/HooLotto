// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC721} from "openzeppelin-contracts/contracts/token/ERC721/ERC721.sol";

/// @title MockNFT
/// @notice A mock ERC721 NFT for testing NFT boost functionality
contract MockNFT is ERC721 {
    uint256 private _tokenIdCounter;

    constructor(string memory name, string memory symbol) ERC721(name, symbol) {}

    /// @notice Mints a new NFT to the recipient
    /// @param to The recipient address
    /// @return tokenId The minted token ID
    function mint(address to) external returns (uint256 tokenId) {
        tokenId = ++_tokenIdCounter;
        _mint(to, tokenId);
    }

    /// @notice Burns an NFT
    /// @param tokenId The token ID to burn
    function burn(uint256 tokenId) external {
        require(ownerOf(tokenId) == msg.sender, "Not owner");
        _burn(tokenId);
    }
}
